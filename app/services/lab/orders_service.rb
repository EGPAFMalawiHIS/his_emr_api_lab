# frozen_string_literal: true

require_relative 'order_location_resolver'
require_relative 'lims/exceptions'

module Lab
  ##
  # Manage lab orders.
  #
  # Lab orders are just ordinary openmrs orders with extra metadata that
  # separates them from other orders. Lab orders have an order type of 'Lab'
  # with the order's test type as the order's concept. The order's start
  # date is the day the order is made. Additional information pertaining to
  # the order is stored as observations that point to the order. The
  # specimen types, requesting clinician, target lab, and reason for test
  # are saved as observations to the order. Refer to method #order_test for
  # more information.
  module OrdersService
    class << self
      ##
      # Create a lab order.
      #
      # Parameters schema:
      #
      #     {
      #       encounter_id: {
      #         type: :integer,
      #         required: :false,
      #         description: 'Attach order to this if program_id and patient_id are not provided'
      #       },
      #       program_id: { type: :integer, required: false },
      #       patient_id: { type: :integer, required: false }
      #       specimen: { type: :object, properties: { concept_id: :integer }, required: %i[concept_id] },
      #       test_type_ids: {
      #         type: :array,
      #         items: {
      #           type: :object,
      #           properties: { concept_id: :integer },
      #           required: %i[concept_id]
      #         }
      #       },
      #       start_date: { type: :datetime }
      #       accession_number: { type: :string }
      #       target_lab: { type: :string },
      #       reason_for_test_id: { type: :integer },
      #       requesting_clinician: { type: :string }
      #     }
      #
      # encounter_id: is an ID of the encounter the lab order is to be created under
      # test_type_id: is a concept_id of the name of test being ordered
      # specimen_type_id: is a list of IDs for the specimens to be tested (can be ommited)
      # target_lab: is the name of the lab where test will be carried out
      # reason_for_test_id: is a concept_id for a (standard) reason of why the test is being carried out
      # requesting_clinician: Name of the clinician requesting the test (defaults to current user)
      def order_test(order_params)
        serialized_order = nil
        order_id = nil
        patient_id = nil

        Order.transaction do
          encounter = find_encounter(order_params)
          if order_params[:accession_number].present?
            begin
              raise 'Accession number already exists' if check_tracking_number(order_params[:accession_number])
            rescue Lab::Lims::ValidationUnavailable => e
              # Log warning but allow order creation to proceed
              # User should have been prompted to confirm on the frontend
              Rails.logger.warn("Creating order with unvalidated accession number: #{e.message}")
            end
          end

          order = create_order(encounter, order_params)

          attach_test_method(order, order_params) if order_params[:test_method]
          add_order_location(order, order_params)

          # Create initial order status trail
          create_initial_order_status_trail(order)

          Lab::TestsService.create_tests(order, order_params[:date], order_params[:tests])

          # Reload order to include status trails and tests
          order = Lab::LabOrder.prefetch_relationships.find(order.order_id)

          serialized_order = Lab::LabOrderSerializer.serialize_order(
            order, requesting_clinician: add_requesting_clinician(order, order_params),
                   reason_for_test: add_reason_for_test(order, order_params),
                   target_lab: add_target_lab(order, order_params),
                   comment_to_fulfiller: add_comment_to_fulfiller(order, order_params)
          )

          # Store IDs for notification after transaction commits
          order_id = order.order_id
          patient_id = order.patient_id
        end

        # Publish notification AFTER transaction commits
        # This ensures the order is visible in the database before rebuilding
        ActiveSupport::Notifications.instrument(
          'lab.order_created',
          patient_id: patient_id,
          order_id: order_id,
          accession_number: serialized_order[:accession_number],
          timestamp: Time.current
        )

        serialized_order
      end

      def attach_test_method(order, order_params)
        create_order_observation(
          order,
          Lab::Metadata::TEST_METHOD_CONCEPT_NAME,
          order_params[:date],
          value_coded: order_params[:test_method]
        )
      end

      def update_order(order_id, params)
        specimen_id = params.dig(:specimen, :concept_id)
        raise ::InvalidParameterError, 'Specimen concept_id is required' unless specimen_id

        order = Lab::LabOrder.find(order_id)
        if order.concept_id != unknown_concept_id && !params[:force_update]&.casecmp?('true')
          raise ::UnprocessableEntityError, "Can't change order specimen once set"
        end

        if specimen_id.to_i != order.concept_id
          Rails.logger.debug("Updating order ##{order.order_id}")
          order.update!(concept_id: specimen_id,
                        discontinued: true,
                        discontinued_by: User.current.user_id,
                        discontinued_date: params[:date]&.to_date || Time.now,
                        discontinued_reason_non_coded: 'Sample drawn/updated')
        end

        reason_for_test = params[:reason_for_test] || params[:reason_for_test_id]

        if reason_for_test
          Rails.logger.debug("Updating reason for test on order ##{order.order_id}")
          update_reason_for_test(order, Concept.find(reason_for_test)&.id,
                                 force_update: params.fetch('force_update', false))
        end

        Lab::LabOrderSerializer.serialize_order(order)
      end

      # Whether the order is still waiting for its sample: requested, not drawn, and none of its tests moved on
      # (an order from before the Requested status, or one the lab has already received, is not).
      def awaiting_draw?(order)
        order_statuses = Observation.where(order_id: order.order_id, concept_id: status_concept_ids('Lab Order Status'))
                                    .pluck(:value_text).map(&:to_s)
        return false unless order_statuses.any? { |status| status.casecmp?('Requested') }
        return false if order_statuses.any? { |status| status.casecmp?('Drawn') }

        Observation.where(obs_group_id: order_test_ids(order), concept_id: status_concept_ids('Lab Test Status'))
                   .pluck(:value_text).all? { |status| status.to_s.casecmp?('Requested') }
      end

      ##
      # Marks a requested order (and its tests) as drawn, when its label is printed. The order is flagged for the
      # LIMS push like a specimen update. Returns the serialized order, or nil when it was not waiting to be drawn
      # (already drawn, reprinted, or already in the lab).
      def mark_drawn(order_id, date: nil)
        order = Lab::LabOrder.find(order_id)
        return nil unless awaiting_draw?(order)

        drawn_at = (Time.zone.parse(date.to_s) if date.present?) || Time.now
        updated_by = current_user_trail_details
        Order.transaction do
          create_order_status_observation(order:, status: 'Drawn', timestamp: drawn_at, updated_by:)
          Lab::LabTest.where(order_id: order.order_id).each do |test|
            create_test_status_observation(test:, status: 'Drawn', timestamp: drawn_at, updated_by:)
          end
          order.update!(discontinued: true,
                        discontinued_by: User.current&.user_id,
                        discontinued_date: Time.now,
                        discontinued_reason_non_coded: 'Sample drawn/updated')
        end

        ActiveSupport::Notifications.instrument(
          'lab.order_status_changed',
          patient_id: order.patient_id,
          order_id: order.order_id,
          new_status: 'Drawn',
          tracking_number: order.accession_number,
          timestamp: Time.current
        )

        Lab::LabOrderSerializer.serialize_order(Lab::LabOrder.prefetch_relationships.find(order.order_id))
      end

      def void_order(order_id, reason)
        order = Lab::LabOrder.includes(%i[requesting_clinician reason_for_test target_lab comment_to_fulfiller],
                                       tests: [:result])
                             .find(order_id)

        order.requesting_clinician&.void(reason)
        order.reason_for_test&.void(reason)
        order.comment_to_fulfiller&.void(reason)
        order.target_lab&.void(reason)
        order_observation(order, Lab::Metadata::ORDER_LOCATION_CONCEPT_NAME)&.void(reason)

        order.tests.each { |test| test.void(reason) }
        order.void(reason)
      end

      def check_tracking_number(tracking_number)
        accession_number_exists?(tracking_number) || nlims_accession_number_exists?(tracking_number)
      end

      def update_order_status(order_params)
        # find the order
        order = find_order(order_params['tracking_number'])

        # Statuses form the order's trail and the newest one is the current
        # status, so earlier ones are kept. Voiding them here made the pull
        # worker re-create the whole trail on its next run, and the two kept
        # adding copies of the same statuses.
        save_order_status_trail(order, order_params) if order_params['status']
        create_rejection_notification(order_params) if order_params['status'] == 'test-rejected'

        # Publish notification that order status has changed
        ActiveSupport::Notifications.instrument(
          'lab.order_status_changed',
          patient_id: order.patient_id,
          order_id: order.order_id,
          new_status: order_params['status'],
          tracking_number: order_params['tracking_number'],
          timestamp: Time.current
        )
      end

      def update_order_result(order_params)
        # Extract tracking number from nested structure if present
        tracking_number = order_params['tracking_number'] || order_params.dig('order', 'tracking_number')
        order = find_order(tracking_number)

        order_dto = Lab::Lims::OrderSerializer.serialize_order(order)

        # Handle results if present in the old format
        patch_order_dto_with_lims_results!(order_dto, order_params['results']) if order_params['results']

        # Handle test results in NLIMS format
        if order_params['tests']
          # Extract test results from NLIMS tests payload
          test_results = {}
          order_params['tests'].each do |test_data|
            test_name = test_data.dig('test_type', 'name')
            next unless test_name && test_data['test_results']

            test_results[test_name] = {
              'results' => test_data['test_results'].each_with_object({}) do |result, formatted|
                measure_name = result.dig('measure', 'name')
                result_value = result.dig('result', 'value')
                next unless measure_name && result_value

                formatted[measure_name] = { 'result_value' => result_value }
              end,
              'result_date' => test_data['test_results'].first&.dig('result', 'result_date'),
              'result_entered_by' => {}
            }
          end

          patch_order_dto_with_lims_results!(order_dto, test_results) unless test_results.empty?
        end

        # Save order status trail if available from NLIMS
        if order_params['order'] && order_params['order']['status_trail']
          save_order_status_trails_from_nlims(order, order_params['order']['status_trail'])
        end

        # Save test status trails if available from NLIMS
        save_test_status_trails_from_nlims(order, order_params['tests']) if order_params['tests']

        Lab::Lims::PullWorker.new(nil).process_order(order_dto)

        # Units, ranges, remarks and culture (NLIMS sends them beside `results`)
        return unless ResultDetails.apply_from_nlims(order.order_id, order_params['nlims_tests'])

        ActiveSupport::Notifications.instrument('lab.results_saved', patient_id: order.patient_id,
                                                                     order_id: order.order_id, timestamp: Time.current)
      end

      def lab_orders(start_date, end_date, concept_id = nil, include_data: false, location_id: nil)
        tests = Lab::LabTest.unscoped.where('date_created >= ? AND date_created <= ?', start_date, end_date)
        tests = tests.where(voided: false, concept: ConceptName.where(name: Lab::Metadata::TEST_TYPE_CONCEPT_NAME))
        tests = tests.where(value_coded: concept_id) if concept_id
        tests = tests.where(location_id: location_id) if location_id
        orders = Lab::LabOrder.where(order_id: tests.pluck(:order_id))
        data = {
          count: orders.count,
          last_order_date: last_order_date(location_id),
          lab_orders: []
        }
        if (include_data.present? && include_data == 'true')
          data[:lab_orders] = orders.map do |order|
            Lab::LabOrderSerializer.serialize_order(
              order, requesting_clinician: order.requesting_clinician,
                     reason_for_test: order.reason_for_test,
                     target_lab: order.target_lab
            )
          end
        end
        data
      end

      private

      # Without a location this is the latest lab order overall (unchanged behaviour). With a location
      # it is the latest lab order whose tests were drawn there, so a central EMR serving many sites
      # reports each site's own last order instead of the latest order across all sites.
      def last_order_date(location_id)
        return Lab::LabOrder.last&.start_date&.to_date if location_id.blank?

        order_ids = Lab::LabTest.unscoped
                                .where(voided: false, location_id:,
                                       concept: ConceptName.where(name: Lab::Metadata::TEST_TYPE_CONCEPT_NAME))
                                .select(:order_id)
        Lab::LabOrder.where(order_id: order_ids).maximum(:start_date)&.to_date
      end

      def create_rejection_notification(order_params)
        order = find_order order_params['tracking_number']
        data = { type: 'LIMS',
                 specimen: ConceptName.find_by(concept_id: order.concept_id)&.name,
                 accession_number: order&.accession_number,
                 order_date: order&.start_date,
                 arv_number: find_arv_number(order.patient_id),
                 patient_id: order.patient_id,
                 ordered_by: order&.provider&.person&.name,
                 rejection_reason: order_params['comments'].presence || order_params['status_reason'] }.as_json
        NotificationService.new.create_notification('LIMS', data)
      end

      def find_arv_number(patient_id)
        PatientIdentifier.joins(:type)
                         .merge(PatientIdentifierType.where(name: 'ARV Number'))
                         .where(patient_id: patient_id)
                         .first&.identifier
      end

      def find_order(tracking_number)
        Lab::LabOrder.find_by_accession_number(tracking_number)
      end

      def patch_order_dto_with_lims_results!(order_dto, results)
        order_dto.merge!(
          '_id' => order_dto[:tracking_number],
          '_rev' => 0,
          'test_results' => results.each_with_object({}) do |result, formatted_results|
            test_name, measures = result
            result_date = measures.delete('result_date')

            formatted_results[test_name] = {
              results: measures.each_with_object({}) do |measure, processed_measures|
                processed_measures[measure[0]] = { 'result_value' => measure[1] }
              end,
              result_date: result_date,
              result_entered_by: {}
            }
          end
        )
      end

      ##
      # Extract an encounter from the given parameters.
      #
      # Uses an encounter_id to retrieve an encounter if provided else
      # a 'Lab' encounter is created using the provided program_id and
      # patient_id.
      def find_encounter(order_params)
        encounter_id = order_params[:encounter_id] || order_params[:encounter]
        patient_id = order_params[:patient_id] || order_params[:patient]
        visit = order_params[:visit]
        location_id = location_id_from_order_params(order_params)

        if order_params[:encounter] || order_params[:encounter_id]
          encounter = Encounter.unscoped.find(encounter_id)
          encounter.update!(location_id:) if location_id.present? && encounter.respond_to?(:location_id) && encounter.location_id.blank?
          return encounter
        end
        raise StandardError, 'encounter_id|uuid or patient_id|uuid required' unless patient_id

        encounter = Encounter.new
        encounter.patient = Patient.find(patient_id)
        encounter.encounter_type = EncounterType.find_by_name!(Lab::Metadata::ENCOUNTER_TYPE_NAME)
        encounter.encounter_datetime = order_params[:date] || Date.today
        encounter.visit = Visit.find_by_uuid(visit) if Encounter.column_names.include?('visit_id')
        encounter.provider_id = User.current&.person&.id if Encounter.column_names.include?('provider_id')
        if Encounter.column_names.include?('program_id') && order_params[:program_id].present?
          encounter.program_id = order_params[:program_id]
        end
        encounter.location_id = location_id if Encounter.column_names.include?('location_id') && location_id.present?
        encounter.save!
        encounter.reload
      end

      def create_order(encounter, params)
        access_number = params[:accession_number] || next_accession_number(params[:date]&.to_date || Date.today)
        raise 'Accession Number cannot be blank' unless access_number.present?
        raise 'Accession cannot be this short' unless access_number.length > 6

        concept = params.dig(:specimen, :concept)
        concept ||= params.dig(:specimen, :concept_id)
        concept ||= unknown_concept_id

        order_type = nil
        order_type = OrderType.find_by_order_type_id!(params[:order_type_id])&.id if params[:order_type_id].present?

        order = Lab::LabOrder.new
        order.order_type_id = order_type || OrderType.find_by_name!(Lab::Metadata::ORDER_TYPE_NAME).id
        order.concept_id = Concept.find(concept)&.id
        order.encounter_id = encounter.id
        order.patient_id = encounter.patient.id
        order.date_created = params[:date]&.to_date || Date.today if order.respond_to?(:date_created)
        order.start_date = params[:date]&.to_date || Date.today if order.respond_to?(:start_date)
        order.auto_expire_date = params[:end_date]
        # NOTE: comment_to_fulfiller is a has_one association, not a field
        # It will be created via add_comment_to_fulfiller method
        order.accession_number = access_number
        order.orderer = User.current&.user_id

        order.save!

        order.reload
      end

      def accession_number_exists?(accession_number)
        Lab::LabOrder.unscoped.where(accession_number:, voided: 0).exists?
      end

      def nlims_accession_number_exists?(accession_number)
        # No config file means NLIMS is not configured, same as no lims_api entry.
        config_path = Rails.root.join('config', 'application.yml')
        return false unless File.exist?(config_path)

        config = YAML.load_file(config_path)
        return false unless config['lims_api']

        # fetch from the rest api and check if it exists
        lims_api = Lab::Lims::ApiFactory.create_api
        lims_api.verify_tracking_number(accession_number).present?
      rescue StandardError => e
        # Log the error for debugging
        Rails.logger.error("Failed to verify accession number with NLIMS: #{e.message}")
        Rails.logger.error(e.backtrace.join("\n"))

        # Raise a specific exception indicating validation is unavailable
        # This allows the controller to handle it differently than "accession exists"
        raise Lab::Lims::ValidationUnavailable,
              "Failed to communicate with external service: #{e.message}"
      end

      ##
      # Attach the requesting clinician to an order
      def add_requesting_clinician(order, params)
        create_order_observation(
          order,
          Lab::Metadata::REQUESTING_CLINICIAN_CONCEPT_NAME,
          params[:date],
          value_text: params['requesting_clinician']
        )
      end

      def add_comment_to_fulfiller(order, params)
        create_order_observation(
          order,
          Lab::Metadata::COMMENT_TO_FULFILLER_CONCEPT_NAME,
          params[:date],
          value_text: params['comment_to_fulfiller']
        )
      end

      ##
      # Attach a reason for the order/test
      #
      # Examples of reasons include: Routine, Targeted, Confirmatory, Repeat, or Stat.
      def add_reason_for_test(order, params)
        reason = params[:reason_for_test_id] || params[:reason_for_test]
        reason = Concept.find(reason)
        create_order_observation(
          order,
          Lab::Metadata::REASON_FOR_TEST_CONCEPT_NAME,
          params[:date],
          value_coded: reason.concept_id
        )
      end

      ##
      # Attach the lab where the test is going to get carried out.
      def add_target_lab(order, params)
        return nil unless params['target_lab']

        create_order_observation(
          order,
          Lab::Metadata::TARGET_LAB_CONCEPT_NAME,
          params[:date],
          value_text: params['target_lab']
        )
      end

      ##
      # Attach the ward/area within the facility the order came from. It is
      # sent to LIMS as the order location; the facility stays the sending
      # facility. Skipped (not raised) where the concept doesn't exist yet so
      # ordering keeps working on sites that haven't created it.
      def add_order_location(order, params)
        return nil if params['order_location'].blank?

        unless ConceptName.exists?(name: Lab::Metadata::ORDER_LOCATION_CONCEPT_NAME)
          Rails.logger.warn("Concept '#{Lab::Metadata::ORDER_LOCATION_CONCEPT_NAME}' missing; " \
                            "order location not saved for order ##{order.order_id}")
          return nil
        end

        create_order_observation(
          order,
          Lab::Metadata::ORDER_LOCATION_CONCEPT_NAME,
          params[:date],
          value_text: params['order_location']
        )
      end

      def create_order_observation(order, concept_name, date, **values)
        # Use unscoped to find user regardless of location context
        creator = User.unscoped.find_by(username: 'lab_daemon')
        User.current ||= creator
        values[:location_id] ||= Lab::OrderLocationResolver.location_id_for_order(order)
        Observation.create!(
          order:,
          encounter_id: order.encounter_id,
          person_id: order.patient_id,
          concept_id: ConceptName.find_by_name!(concept_name).concept_id,
          obs_datetime: date&.to_time || Time.now,
          **values
        )
      end

      def next_accession_number(date = nil)
        Lab::AccessionNumberService.next_accession_number(date)
      end

      def unknown_concept_id
        ConceptName.find_by_name!('Unknown').concept_id
      end

      def update_reason_for_test(order, concept_id, force_update: false)
        raise InvalidParameterError, "Reason for test can't be blank" if concept_id.blank?

        current_reason_for_test = order_observation(order, Lab::Metadata::REASON_FOR_TEST_CONCEPT_NAME)
        return if current_reason_for_test&.value_coded == concept_id

        if current_reason_for_test&.value_coded && !force_update
          raise InvalidParameterError,
                "Can't change reason for test once set"
        end

        current_reason_for_test&.delete
        date = order.start_date if order.respond_to?(:start_date)
        date ||= order.date_created
        add_reason_for_test(order, date: date, reason_for_test_id: concept_id)
      end

      def location_id_from_order_params(order_params)
        order_params[:location_id] ||
          order_params[:order_location_id] ||
          Lab::OrderLocationResolver.location_from_name(order_params[:order_location])&.location_id ||
          Lab::OrderLocationResolver.location_from_name(order_params['order_location'])&.location_id ||
          Lab::OrderLocationResolver.location_from_name(order_params[:target_lab])&.location_id ||
          Lab::OrderLocationResolver.location_from_name(order_params['target_lab'])&.location_id
      end

      def order_observation(order, concept_name)
        concept = ConceptName.where(name: concept_name).select(:concept_id)
        Observation.unscoped.where(order_id: order.order_id, concept_id: concept, voided: 0)
                   .order(:date_created, :obs_id)
                   .first
      end

      # A new order is only requested: it is drawn once its label is printed (see mark_drawn).
      def create_initial_order_status_trail(order)
        create_order_status_observation(
          order: order,
          status: 'Requested',
          timestamp: order.start_date || order.date_created || Time.now,
          updated_by: {
            'first_name' => User.current&.person&.names&.first&.given_name,
            'last_name' => User.current&.person&.names&.first&.family_name,
            'id' => User.current&.user_id&.to_s,
            'phone_number' => nil
          }
        )
      rescue StandardError => e
        Rails.logger.warn("Failed to create initial order status trail: #{e.message}")
      end

      def current_user_trail_details
        {
          'first_name' => User.current&.person&.names&.first&.given_name,
          'last_name' => User.current&.person&.names&.first&.family_name,
          'id' => User.current&.user_id&.to_s,
          'phone_number' => nil
        }
      end

      def status_concept_ids(name)
        ConceptName.where(name:).select(:concept_id)
      end

      def order_test_ids(order)
        Lab::LabTest.where(order_id: order.order_id).select(:obs_id)
      end

      def save_order_status_trail(order, status_params)
        create_order_status_observation(
          order: order,
          status: status_params['status'],
          timestamp: status_params['status_time'] || Time.now,
          updated_by: ResultDetails.status_by(status_params)
        )
      end

      def save_order_status_trails_from_nlims(order, status_trail)
        return unless status_trail.is_a?(Array)

        status_trail.each do |trail_entry|
          create_order_status_observation(
            order: order,
            status: trail_entry['status'],
            timestamp: trail_entry['timestamp'],
            updated_by: ResultDetails.status_by(trail_entry)
          )
        end
      end

      def save_test_status_trails_from_nlims(order, tests)
        return unless tests.is_a?(Array)

        tests.each do |test_data|
          next unless test_data['status_trail'].is_a?(Array)

          # Find the test by test_type
          test_name = test_data.dig('test_type', 'name')
          next unless test_name

          # Find concept for this test
          concept = Lab::Lims::Utils.find_concept_by_name(test_name)
          next unless concept

          # Find the test observation without the daemon's current-location scope.
          test = Lab::LabTest.unscoped.find_by(order_id: order.order_id, value_coded: concept.concept_id, voided: 0)
          next unless test

          # Save each status trail entry
          test_data['status_trail'].each do |trail_entry|
            create_test_status_observation(
              test: test,
              status: trail_entry['status'],
              timestamp: trail_entry['timestamp'],
              updated_by: ResultDetails.status_by(trail_entry)
            )
          end
        end
      end

      # Creates an observation for order status trail using obs table
      def create_order_status_observation(order:, status:, timestamp:, updated_by: {})
        # Find concept
        order_status_concept = ConceptName.find_by(name: 'Lab Order Status')&.concept

        unless order_status_concept
          Rails.logger.warn('Missing Lab Order Status concept')
          return
        end

        # Check if this exact status already exists; keep a rejection reason the lab added later
        existing_status = Observation.unscoped.find_by(
          person_id: order.patient_id,
          order_id: order.order_id,
          concept_id: order_status_concept.concept_id,
          value_text: status,
          obs_datetime: timestamp,
          voided: 0
        )
        return ResultDetails.fill_status_reason(existing_status, updated_by) if existing_status

        location_id = Lab::OrderLocationResolver.location_id_for_order(order)

        # Create status observation
        Observation.create!(
          person_id: order.patient_id,
          encounter_id: order.encounter_id,
          order_id: order.order_id,
          concept_id: order_status_concept.concept_id,
          value_text: status, # Store status as text
          obs_datetime: timestamp,
          comments: updated_by.to_json,
          creator: User.current&.user_id,
          location_id:,
          date_created: Time.now,
          uuid: SecureRandom.uuid
        )
      rescue StandardError => e
        Rails.logger.error("Failed to create order status observation: #{e.message}")
        Rails.logger.error(e.backtrace.first(5).join("\n"))
      end

      # Creates an observation for test status trail using obs table
      def create_test_status_observation(test:, status:, timestamp:, updated_by: {})
        # Find concept
        test_status_concept = ConceptName.find_by(name: 'Lab Test Status')&.concept

        unless test_status_concept
          Rails.logger.warn('Missing Lab Test Status concept')
          return
        end

        # Check if this exact status already exists; keep a rejection reason the lab added later
        existing_status = Observation.unscoped.find_by(
          person_id: test.person_id,
          obs_group_id: test.obs_id,
          concept_id: test_status_concept.concept_id,
          value_text: status,
          obs_datetime: timestamp,
          voided: 0
        )
        return ResultDetails.fill_status_reason(existing_status, updated_by) if existing_status

        location_id = Lab::OrderLocationResolver.location_id_for_test(test)

        # Create status observation
        Observation.create!(
          person_id: test.person_id,
          encounter_id: test.encounter_id,
          obs_group_id: test.obs_id, # Link to parent test observation
          concept_id: test_status_concept.concept_id,
          value_text: status, # Store status as text
          obs_datetime: timestamp,
          comments: updated_by.to_json,
          creator: User.current&.user_id,
          location_id:,
          date_created: Time.now,
          uuid: SecureRandom.uuid
        )
      rescue StandardError => e
        Rails.logger.error("Failed to create test status observation: #{e.message}")
        Rails.logger.error(e.backtrace.first(5).join("\n"))
      end
    end
  end
end
