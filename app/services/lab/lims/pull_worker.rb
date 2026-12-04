# frozen_string_literal: true

require_relative '../order_location_resolver'

module Lab
  module Lims
    ##
    # Pulls orders from a Lims API object and saves them to the local database.
    class PullWorker
      attr_reader :lims_api, :start_date, :accession_numbers

      include Utils # for logger

      LIMS_LOG_PATH = Rails.root.join('log', 'lims')
      UNMAPPED_ORDER_REASON = 'Order not mapped to LIMS: pull worker does not create orders'
      DECEASED_PATIENT_REASON = "Order dated after patient's death"

      def initialize(lims_api, start_date: nil, accession_numbers: [], patient_id: nil)
        @lims_api = lims_api
        @start_date = start_date
        @accession_numbers = accession_numbers
        @patient_id = patient_id
      end

      ##
      # Pulls orders from the LIMS queue and writes them to the local database
      def pull_orders(batch_size: 10_000, **)
        logger.info("Retrieving LIMS orders starting from #{last_seq}")

        lims_api.consume_orders(from: last_seq, limit: batch_size, start_date: start_date, accession_numbers: accession_numbers, **) do |order_dto, context|
          logger.debug("Retrieved order ##{order_dto[:tracking_number]}: #{order_dto}")

          patient = find_patient_by_nhid(order_dto[:patient][:id], order_dto[:tracking_number])
          unless patient
            logger.debug("Discarding order: Non local patient ##{order_dto[:patient][:id]} on order ##{order_dto[:tracking_number]}")
            order_rejected(order_dto, "Patient NPID, '#{order_dto[:patient][:id]}', didn't match any local NPIDs")
            next
          end

          if order_dto[:tests].empty?
            logger.debug("Discarding order: Missing tests on order ##{order_dto[:tracking_number]}")
            order_rejected(order_dto, 'Order is missing tests')
            next
          end

          diff = match_patient_demographics(patient, order_dto['patient'])
          if diff.empty?
            save_order(patient, order_dto)
            order_saved(order_dto)
          else
            save_failed_import(order_dto, 'Demographics not matching', diff)
          end

          update_last_seq(context.current_seq)
        rescue Lab::Lims::DuplicateNHID
          logger.warn("Failed to import order due to duplicate patient NHID: #{order_dto[:patient][:id]}")
          save_failed_import(order_dto, "Duplicate local patient NHID: #{order_dto[:patient][:id]}")
        rescue MissingAccessionNumber
          logger.warn("Failed to import order due to missing accession number: #{order_dto[:_id]}")
          save_failed_import(order_dto, 'Order missing tracking number')
        rescue LimsException => e
          logger.warn("Failed to import order due to #{e.class} - #{e.message}")
          save_failed_import(order_dto, e.message)
        end
      end

      def process_order(order_dto)
        patient = find_patient_by_nhid(order_dto[:patient][:id], order_dto[:tracking_number])
        unless patient
          logger.debug("Discarding order: Non local patient ##{order_dto[:patient][:id]} on order ##{order_dto[:tracking_number]}")
          order_rejected(order_dto, "Patient NPID, '#{order_dto[:patient][:id]}', didn't match any local NPIDs")
          return
        end

        if order_dto[:tests].empty?
          logger.debug("Discarding order: Missing tests on order ##{order_dto[:tracking_number]}")
          order_rejected(order_dto, 'Order is missing tests')
          return
        end

        diff = match_patient_demographics(patient, order_dto['patient'])
        if diff.empty?
          save_order(patient, order_dto)
          order_saved(order_dto)
        else
          save_failed_import(order_dto, 'Demographics not matching', diff)
        end
      end

      protected

      def order_saved(order_dto)
        order_dto
      end

      def order_rejected(order_dto, message); end

      def last_seq
        File.open(last_seq_path, File::RDONLY | File::CREAT, 0o644) do |fin|
          data = fin.read&.strip
          return nil if data.blank?

          return data
        end
      end

      def update_last_seq(last_seq)
        File.open(last_seq_path, File::WRONLY | File::CREAT, 0o644) do |fout|
          fout.flock(File::LOCK_EX)

          fout.write(last_seq.to_s)
        end
      end

      private

      def find_patient_by_nhid(nhid, accession_number)
        national_id_type = PatientIdentifierType.where(name: ['National id', 'Old Identification Number'])
        identifiers = PatientIdentifier.where(type: national_id_type, identifier: nhid)
                                       .joins('INNER JOIN person ON person.person_id = patient_identifier.patient_id AND person.voided  = 0')
        if identifiers.count.zero?
          identifiers = PatientIdentifier.unscoped
                                         .where(voided: 1, type: national_id_type, identifier: nhid)
                                         .joins('INNER JOIN person ON person.person_id = patient_identifier.patient_id AND person.voided  = 0')
        end

        # Joining to person above to ensure that the person is not voided,
        # it was noted at one site that there were some people that were voided
        # upon merging but the patient and patient_identifier was not voided

        return nil if identifiers.count.zero?

        patients = Patient.where(patient_id: identifiers.select(:patient_id))
                          .distinct(:patient_id)
                          .all
        order = Order.find_by(patient_id: patients.select(:patient_id), accession_number: accession_number)
        raise Lab::Lims::LimsException, "Order #{accession_number} does not exists for patient #{nhid}" if order.nil?

        order.patient
      end

      ##
      # Matches a local patient's demographics to a LIMS patient's demographics
      def match_patient_demographics(local_patient, lims_patient)
        diff = {}
        person = Person.find(local_patient.id)
        person_name = PersonName.find_by_person_id(local_patient.id)

        unless (person.gender.blank? && lims_patient['gender'].blank?) \
          || person.gender&.first&.casecmp?(lims_patient['gender']&.first)
          diff[:gender] = { local: person.gender, lims: lims_patient['gender'] }
        end

        unless names_match?(person_name&.given_name, lims_patient['first_name'])
          diff[:given_name] = { local: person_name&.given_name, lims: lims_patient['first_name'] }
        end

        unless names_match?(person_name&.family_name, lims_patient['last_name'])
          diff[:family_name] = { local: person_name&.family_name, lims: lims_patient['last_name'] }
        end

        diff
      end

      def names_match?(name1, name2)
        name1 = name1&.gsub("'", '')&.strip
        name2 = name2&.gsub("'", '')&.strip

        return true if name1.blank? && name2.blank?

        return false if name1.blank? || name2.blank?

        name1.casecmp?(name2)
      end

      ##
      # Applies a LIMS order to the local order it is mapped to.
      #
      # Orders are only ever created in the EMR, never by the pull worker.
      # find_patient_by_nhid only lets an order through when a local order with
      # the same accession number already exists, so creating one here would
      # always produce a duplicate. Orders without a LIMS mapping (e.g. legacy
      # orders, or new orders the push worker has not sent yet) are skipped and
      # recorded once in lab_lims_failed_imports for review. So are orders
      # dated after the patient's death.
      #
      # Returns the updated order, or nil if the order was skipped.
      def save_order(patient, order_dto)
        raise MissingAccessionNumber if order_dto[:tracking_number].blank?

        logger.info("Importing LIMS order ##{order_dto[:tracking_number]}")

        death_date = death_date_before_order(patient, order_dto)
        if death_date
          order_date = lims_order_date(order_dto)
          logger.warn("Not importing order ##{order_dto[:tracking_number]}: dated #{order_date}, after patient's death on #{death_date}")
          record_skipped_order(order_dto, DECEASED_PATIENT_REASON, { order_date:, death_date: })
          return nil
        end

        mapping = find_order_mapping_by_lims_id(order_dto[:_id])

        unless mapping
          logger.warn("Not creating order ##{order_dto[:tracking_number]} from LIMS: no LIMS mapping for local order")
          record_skipped_order(order_dto, UNMAPPED_ORDER_REASON)
          return nil
        end

        @tests_added_from_lims = false
        @lab_data_changed = false
        order = ActiveRecord::Base.transaction do
          order = update_order(patient, mapping.order_id, order_dto)
          mapping.update(pulled_at: Time.now)

          order
        end

        # After the commit, so whatever rebuilds on this event sees the new tests.
        publish_tests_added(patient, mapping.order_id, order_dto) if @tests_added_from_lims
        publish_result_details_saved(patient, mapping.order_id) if @lab_data_changed

        order
      end

      ##
      # Returns the patient's death date if the order is dated after it, else nil.
      #
      # Orders dated on or before the death date are still imported, so results
      # for samples drawn before death keep arriving.
      def death_date_before_order(patient, order_dto)
        person = Person.unscoped.find_by(person_id: patient.patient_id)
        return nil unless person && ActiveModel::Type::Boolean.new.cast(person.dead) && person.death_date

        death_date = person.death_date.to_date
        death_date if lims_order_date(order_dto) > death_date
      end

      def lims_order_date(order_dto)
        raise LimsException, 'Order missing created date' if order_dto[:date_created].blank?

        Utils.parse_date(order_dto[:date_created]).to_date
      end

      # The REST pull re-selects skipped orders on every run, so each one is
      # recorded only once instead of adding a row per run.
      def record_skipped_order(order_dto, reason, diff = nil)
        LimsFailedImport.find_or_create_by!(lims_id: order_dto[:_id],
                                            tracking_number: order_dto[:tracking_number],
                                            reason:) do |failed_import|
          failed_import.patient_nhid = order_dto.dig(:patient, :id)
          failed_import.diff = diff&.to_json
        end
      rescue StandardError => e
        logger.error("Failed to record skipped order ##{order_dto[:tracking_number]}: #{e.message}")
      end

      def update_order(patient, order_id, order_dto)
        logger.debug("Updating order ##{order_dto['_id']}")
        params = order_dto.to_order_service_params(patient_id: patient.patient_id)
        params[:location_id] ||= Lab::OrderLocationResolver.location_id_for_order_id(order_id, facility_name: order_dto[:sending_facility])
        keep_local_specimen(order_id, params) unless specimen_update_allowed?(order_id)
        order = OrdersService.update_order(order_id, params.merge(force_update: 'true'))

        # Before the status trails and results, which only land on tests the order has
        add_tests_from_lims(order_id, order_dto['lims_tests'])

        # Extract and save status trails from NLIMS
        save_status_trails_from_nlims(order, order_dto)

        # Update results if present
        update_results(order, order_dto['test_results']) unless order_dto['test_results'].empty?

        # Units, ranges, remarks and culture, also when the lab changed them after
        # the results were first saved
        @lab_data_changed = true if ResultDetails.apply_from_nlims(order_id, order_dto['nlims_tests'])

        order
      end

      ##
      # Creates the tests the lab (e.g. IBLIS) added to the order after it left
      # the EMR: every test on the LIMS order that the local order never had.
      # A test the EMR voided is not brought back.
      def add_tests_from_lims(order_id, lims_tests)
        return if lims_tests.blank?

        lab_order = Lab::LabOrder.unscoped.find(order_id)
        lims_tests.each do |lims_test|
          test_concept = Utils.find_concept_by_name(Utils.translate_test_name(lims_test['name']))
          unless test_concept
            logger.warn("Not adding LIMS test '#{lims_test['name']}' to order ##{lab_order.accession_number}: unknown test name")
            next
          end
          next if LabTest.unscoped.exists?(order_id:, value_coded: test_concept.concept_id)

          logger.info("Adding LIMS test '#{lims_test['name']}' to order ##{lab_order.accession_number}")
          TestsService.create_tests(lab_order, lims_test['date'], [{ concept_id: test_concept.concept_id }])
          @tests_added_from_lims = true
        end
      end

      # Statuses, rejection reasons or result details changed: rebuild the
      # patient's lab data in CouchDB, like any other saved result
      def publish_result_details_saved(patient, order_id)
        ActiveSupport::Notifications.instrument('lab.results_saved', patient_id: patient.patient_id, order_id:,
                                                                     timestamp: Time.current)
      end

      def publish_tests_added(patient, order_id, order_dto)
        ActiveSupport::Notifications.instrument(
          'lab.tests_added',
          patient_id: patient.patient_id,
          order_id:,
          accession_number: order_dto[:tracking_number],
          timestamp: Time.current
        )
      end

      ##
      # LIMS may only set the specimen of an order whose sample has not been
      # drawn yet (specimen 'Unknown') and that has no results. Any other order
      # keeps its local specimen, so a sync can never change or discontinue an
      # order that has already been drawn or resulted.
      def specimen_update_allowed?(order_id)
        order = Lab::LabOrder.unscoped.find(order_id)

        order.concept_id == unknown_specimen_concept_id && !order_has_results?(order_id)
      end

      def keep_local_specimen(order_id, params)
        local_specimen_id = Lab::LabOrder.unscoped.find(order_id).concept_id
        lims_specimen_id = params.dig(:specimen, :concept_id)

        if lims_specimen_id.present? && lims_specimen_id.to_i != local_specimen_id
          logger.info("Keeping local specimen ##{local_specimen_id} on order ##{order_id}, ignoring LIMS specimen ##{lims_specimen_id}")
        end

        params[:specimen] = { concept_id: local_specimen_id }
      end

      def unknown_specimen_concept_id
        @unknown_specimen_concept_id ||= ConceptName.find_by(name: Lab::Metadata::UNKNOWN_SPECIMEN)&.concept_id
      end

      def order_has_results?(order_id)
        result_concept = ConceptName.where(name: Lab::Metadata::TEST_RESULT_CONCEPT_NAME).select(:concept_id)

        Observation.unscoped.where(order_id:, concept_id: result_concept, voided: 0).exists?
      end

      def update_results(order, lims_results)
        logger.debug("Updating results for order ##{order[:accession_number]}: #{lims_results}")

        lims_results.each do |test_name, test_results|
          test = find_test(order['id'], test_name)
          unless test
            logger.warn("Couldn't find test, #{test_name}, in order ##{order[:id]}")
            next
          end

          next if test.result || test_results['results'].blank?

          result_date = Time.now
          measures = test_results['results'].map do |indicator, value|
            measure = find_measure(order, indicator, value)
            result_date = value['result_date'] || result_date
            next nil unless measure

            measure
          end

          measures = measures.compact
          next if measures.empty?

          creator = format_result_entered_by(test_results['result_entered_by'])

          ResultsService.create_results(test.id, { provider_id: User.current.person_id,
                                                   date: Utils.parse_date(test_results['result_date'] || result_date,
                                                                          order[:order_date].to_s),
                                                   location_id: Lab::OrderLocationResolver.location_id_for_test(test),
                                                   comments: "LIMS import: Entered by: #{creator}",
                                                   measures: })
        end
      end

      def find_test(order_id, test_name)
        test_name = Utils.translate_test_name(test_name)
        test_concept = Utils.find_concept_by_name(test_name)
        raise "Unknown test name, #{test_name}!" unless test_concept

        LabTest.unscoped.find_by(order_id:, value_coded: test_concept.concept_id, voided: 0)
      end

      def find_measure(_order, indicator_name, value)
        indicator = Utils.find_concept_by_name(indicator_name)
        unless indicator
          logger.warn("Result indicator #{indicator_name} not found in concepts list")
          return nil
        end

        value_modifier, value, value_type = parse_lims_result_value(value)
        return nil if value.blank?

        ActiveSupport::HashWithIndifferentAccess.new(
          indicator: { concept_id: indicator.concept_id },
          value_type:,
          value: value_type == 'numeric' ? value.to_f : value,
          value_modifier: value_modifier.blank? ? '=' : value_modifier
        )
      end

      def parse_lims_result_value(value)
        value = value['result_value']&.strip
        return nil, nil, nil if value.blank?

        match = value&.match(/^(>|=|<|<=|>=)(.*)$/)
        return nil, value, guess_result_datatype(value) unless match

        [match[1], match[2].strip, guess_result_datatype(match[2])]
      end

      def guess_result_datatype(result)
        return 'numeric' if result.strip.match?(/^[+-]?((\d+(\.\d+)?)|\.\d+)$/)

        'text'
      end

      def format_result_entered_by(result_entered_by)
        first_name = result_entered_by['first_name']
        last_name = result_entered_by['last_name']
        phone_number = result_entered_by['phone_number']
        id = result_entered_by['id'] # Looks like a user_id of some sort

        "#{id}:#{first_name} #{last_name}:#{phone_number}"
      end

      def save_status_trails_from_nlims(order, order_dto)
        logger.debug("Saving status trails from NLIMS for order ##{order['order_id'] || order[:order_id]}")
        logger.debug("Order DTO keys: #{order_dto.keys.inspect}")
        logger.debug("Order DTO sample_statuses type: #{order_dto[:sample_statuses].class}")
        logger.debug("Order DTO sample_statuses content: #{order_dto[:sample_statuses].inspect}")

        # Extract order status trail from sample_statuses (NLIMS uses sample_statuses for order status)
        # Note: sample_statuses is an array of single-key hashes
        if order_dto[:sample_statuses].is_a?(Array)
          logger.debug("Found sample_statuses: #{order_dto[:sample_statuses].size} entries")
          save_order_status_trails(order, order_dto[:sample_statuses])
        else
          logger.warn("No sample_statuses found or not an Array: #{order_dto[:sample_statuses].class}")
        end

        # Extract test status trails from test_statuses
        if order_dto['test_statuses'].is_a?(Hash)
          logger.debug("Found test_statuses: #{order_dto['test_statuses'].keys.size} entries")
          save_test_status_trails(order, order_dto['test_statuses'])
        else
          logger.debug("No test_statuses found or not a Hash: #{order_dto['test_statuses'].class}")
        end
      end

      def save_order_status_trails(order, sample_statuses)
        logger.debug("Saving order status trails for order ##{order['order_id'] || order[:order_id]}")
        logger.debug("Sample statuses: #{sample_statuses.inspect}")

        # Find concept
        order_status_concept = ConceptName.find_by(name: 'Lab Order Status')&.concept
        unless order_status_concept
          logger.error('Lab Order Status concept not found')
          return
        end

        order_id = order['order_id'] || order[:order_id] || order['id'] || order[:id]
        lab_order = Lab::LabOrder.find_by(order_id: order_id)
        unless lab_order
          logger.error("Order not found: #{order_id}")
          return
        end
        location_id = Lab::OrderLocationResolver.location_id_for_order(lab_order)

        # sample_statuses is an array of single-key hashes like:
        # [{ "20260225120000" => { "status" => "Drawn", ... } }, { "20260225130000" => { ... } }]
        sample_statuses.each do |trail_entry|
          # Each trail_entry is a hash with one timestamp key
          trail_entry.each_pair do |timestamp_key, status_data|
            next unless status_data.is_a?(Hash) && status_data['status']

            # Parse timestamp (format: YYYYMMDDHHmmss) - already in local timezone from NLIMS conversion
            # Use Time.zone.strptime to prevent Rails from converting timezone during save
            begin
              timestamp = Time.zone.strptime(timestamp_key, '%Y%m%d%H%M%S')
            rescue StandardError => e
              logger.warn("Failed to parse timestamp '#{timestamp_key}': #{e.message}")
              next
            end

            updated_by = ResultDetails.status_by(status_data)

            # Skip if this status has already been recorded for this order (regardless of timestamp),
            # but keep a rejection reason the lab added later
            existing_status = Observation.unscoped.find_by(
              person_id: lab_order.patient_id,
              order_id: order_id,
              concept_id: order_status_concept.concept_id,
              value_text: status_data['status'],
              voided: 0
            )
            if existing_status
              @lab_data_changed = true if ResultDetails.fill_status_reason(existing_status, updated_by)
              logger.debug("Order status already recorded: #{status_data['status']} for order ##{order_id}")
              next
            end

            begin
              Observation.create!(
                person_id: lab_order.patient_id,
                encounter_id: lab_order.encounter_id,
                order_id: order_id,
                concept_id: order_status_concept.concept_id,
                value_text: status_data['status'], # Store status as text
                obs_datetime: timestamp,
                comments: updated_by.to_json,
                creator: User.current&.user_id,
                location_id:,
                date_created: Time.now,
                uuid: SecureRandom.uuid
              )
              @lab_data_changed = true
              logger.info("Created order status trail: #{status_data['status']} at #{timestamp}")
            rescue StandardError => e
              logger.error("Failed to save order status trail: #{e.message}")
              logger.error("  Order ID: #{order_id}")
              logger.error("  Status: #{status_data['status']}")
              logger.error("  Timestamp: #{timestamp}")
            end
          end
        end
      end

      def save_test_status_trails(order, test_statuses)
        # Find test status concept
        test_status_concept = ConceptName.find_by(name: 'Lab Test Status')&.concept
        unless test_status_concept
          logger.error('Lab Test Status concept not found')
          return
        end

        test_statuses.each do |test_name, statuses|
          next unless statuses.is_a?(Hash)

          # Find the test by name
          test_concept = Utils.find_concept_by_name(Utils.translate_test_name(test_name))
          next unless test_concept

          test = Lab::LabTest.unscoped.find_by(order_id: order['order_id'], value_coded: test_concept.concept_id, voided: 0)
          next unless test
          location_id = Lab::OrderLocationResolver.location_id_for_test(test)

          # Process each status in the trail
          statuses.each do |timestamp_key, status_data|
            next unless status_data.is_a?(Hash) && status_data['status']

            # Parse timestamp (format: YYYYMMDDHHmmss) - already in local timezone from NLIMS conversion
            # Use Time.zone.strptime to prevent Rails from converting timezone during save
            begin
              timestamp = Time.zone.strptime(timestamp_key, '%Y%m%d%H%M%S')
            rescue StandardError => e
              logger.warn("Failed to parse timestamp '#{timestamp_key}': #{e.message}")
              next
            end

            updated_by = ResultDetails.status_by(status_data)

            # Skip if this status has already been recorded for this test (regardless of timestamp),
            # but keep a rejection reason the lab added later
            existing_status = Observation.unscoped.find_by(
              person_id: test.person_id,
              obs_group_id: test.obs_id,
              concept_id: test_status_concept.concept_id,
              value_text: status_data['status'],
              voided: 0
            )
            if existing_status
              @lab_data_changed = true if ResultDetails.fill_status_reason(existing_status, updated_by)
              next
            end

            begin
              Observation.create!(
                person_id: test.person_id,
                encounter_id: test.encounter_id,
                obs_group_id: test.obs_id,
                concept_id: test_status_concept.concept_id,
                value_text: status_data['status'], # Store status as text
                obs_datetime: timestamp,
                comments: updated_by.to_json,
                creator: User.current&.user_id,
                location_id:,
                date_created: Time.now,
                uuid: SecureRandom.uuid
              )
              @lab_data_changed = true
              logger.info("Created test status trail: #{status_data['status']} at #{timestamp} for #{test_name}")
            rescue StandardError => e
              logger.error("Failed to save test status trail for #{test_name}: #{e.message}")
            end
          end
        end
      end

      def save_failed_import(order_dto, reason, diff = nil)
        logger.info("Failed to import LIMS order ##{order_dto[:tracking_number]} due to '#{reason}'")
        LimsFailedImport.create!(lims_id: order_dto[:_id],
                                 tracking_number: order_dto[:tracking_number],
                                 patient_nhid: order_dto[:patient][:id],
                                 reason:,
                                 diff: diff&.to_json)
      end

      def last_seq_path
        LIMS_LOG_PATH.join('last_seq.dat')
      end

      def find_order_mapping_by_lims_id(lims_id)
        mapping = Lab::LimsOrderMapping.find_by(lims_id:)
        return nil unless mapping

        return mapping if Lab::LabOrder.where(order_id: mapping.order_id).exists?

        mapping.destroy
        nil
      end
    end
  end
end
