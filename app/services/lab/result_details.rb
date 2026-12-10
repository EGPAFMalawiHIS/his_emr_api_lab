# frozen_string_literal: true

module Lab
  ##
  # Result details the lab system (IBLIS, through NLIMS) prints on its report
  # and MaHIS shows with the results:
  #
  # * per measure: unit and reference range, kept as JSON in the measure obs'
  #   comments (unused on measure obs otherwise);
  # * per test: lab remarks and culture work (organisms grown and their AST),
  #   kept as child obs of the test's result;
  # * per status: why it was rejected and who was told (and, for issued blood,
  #   who collected it and when), kept beside updated_by in the status obs'
  #   comments.
  module ResultDetails
    STATUS_DETAIL_KEYS = %w[status_reason person_talked_to collected_by collection_time].freeze

    class << self
      # JSON for a measure obs' comments, or nil when there is nothing to keep.
      def measure_comments(measure_params)
        params = plain_hash(measure_params)
        details = { 'unit' => params[:unit].presence, 'reference_range' => compact_range(params[:reference_range]) }.compact
        details.empty? ? nil : details.to_json
      end

      # unit, reference_range and an H/L flag for a measure obs.
      def read_measure(measure_obs, value = nil)
        details = parse_json(measure_obs.comments)
        return {} unless details.is_a?(Hash) && (details.key?('unit') || details.key?('reference_range'))

        range = details['reference_range']
        { unit: details['unit'], reference_range: range, abnormal: abnormal_flag(value, range) }.compact
      end

      def abnormal_flag(value, range)
        return nil unless range.is_a?(Hash) && value.to_s.strip.match?(/\A[+-]?\d+(\.\d+)?\z/)

        number = value.to_f
        return 'L' if range['lower'].present? && number < range['lower'].to_f
        return 'H' if range['upper'].present? && number > range['upper'].to_f

        nil
      end

      # Saves remarks and culture under a test's result obs. Returns true when
      # something changed.
      def save_test_details(results_obs, culture: nil, remarks: nil)
        changed = save_detail_obs(results_obs, Metadata::LAB_RESULT_REMARKS_CONCEPT_NAME, remarks.presence)
        culture = normalize_culture(culture)
        save_detail_obs(results_obs, Metadata::ANTIMICROBIAL_SUSCEPTIBILITY_CONCEPT_NAME, culture&.to_json) || changed
      end

      # Test-level detail obs live among the result's children; they are not measures.
      def detail_concept_ids
        ConceptName.where(name: [Metadata::LAB_RESULT_REMARKS_CONCEPT_NAME,
                                 Metadata::ANTIMICROBIAL_SUSCEPTIBILITY_CONCEPT_NAME]).pluck(:concept_id)
      end

      # { culture:, remarks: } for the serializers.
      def test_details(results_obs)
        return {} unless results_obs

        remarks = detail_obs(results_obs, Metadata::LAB_RESULT_REMARKS_CONCEPT_NAME)&.value_text
        culture = parse_json(detail_obs(results_obs, Metadata::ANTIMICROBIAL_SUSCEPTIBILITY_CONCEPT_NAME)&.value_text)
        { culture: culture.presence, remarks: remarks.presence }.compact
      end

      # Applies the NLIMS tests' units, ranges, remarks and culture to an order's
      # results already in MaHIS. Returns true when something changed.
      def apply_from_nlims(order_id, nlims_tests)
        changed = false
        Array.wrap(nlims_tests).each do |nlims_test|
          nlims_test = plain_hash(nlims_test)
          test = find_test(order_id, nlims_test.dig(:test_type, :name))
          results_obs = test&.result
          next unless results_obs

          changed = apply_measure_details(results_obs, nlims_test[:test_results]) || changed
          changed = save_test_details(results_obs, culture: nlims_test[:culture], remarks: nlims_test[:remarks]) || changed
        end
        changed
      end

      # updated_by plus the rejection details, as kept in a status obs' comments.
      def status_by(trail)
        trail = plain_hash(trail)
        plain_hash(trail[:updated_by]).to_h.stringify_keys
                                  .merge(STATUS_DETAIL_KEYS.to_h { |key| [key, trail[key].presence] }.compact)
      end

      # A reason the lab attached after MaHIS first recorded the status.
      def fill_status_reason(status_obs, updated_by)
        return false unless status_obs

        added = updated_by.slice(*STATUS_DETAIL_KEYS).compact
        stored = parse_json(status_obs.comments)
        stored = {} unless stored.is_a?(Hash)
        return false if added.empty? || added.all? { |key, value| stored[key] == value }

        status_obs.update_columns(comments: stored.merge(added).to_json)
        true
      end

      # Splits a status obs' comments into updated_by and the rejection details.
      def read_status(comments)
        data = parse_json(comments)
        return [{}, {}] unless data.is_a?(Hash)

        [data.except(*STATUS_DETAIL_KEYS), data.slice(*STATUS_DETAIL_KEYS).compact]
      end

      private

      def apply_measure_details(results_obs, nlims_results)
        changed = false
        Array.wrap(nlims_results).each do |nlims_result|
          indicator = Lims::Utils.find_concept_by_name(nlims_result.dig(:measure, :name).to_s)
          measure_obs = indicator && results_obs.children.find { |obs| obs.concept_id == indicator.concept_id }
          next unless measure_obs

          comments = measure_comments(nlims_result[:result])
          next if comments.nil? || comments == measure_obs.comments

          measure_obs.update_columns(comments:)
          changed = true
        end
        changed
      end

      def find_test(order_id, test_name)
        return nil if test_name.blank?

        concept = Lims::Utils.find_concept_by_name(Lims::Utils.translate_test_name(test_name))
        concept && LabTest.unscoped.find_by(order_id:, value_coded: concept.concept_id, voided: 0)
      end

      def save_detail_obs(results_obs, concept_name, value)
        concept_id = ConceptName.find_by(name: concept_name)&.concept_id
        unless concept_id
          Rails.logger.warn("Lab::ResultDetails: concept '#{concept_name}' is missing; not saving it")
          return false
        end

        existing = results_obs.children.find { |obs| obs.concept_id == concept_id }
        return false if existing&.value_text == value
        return false if existing.nil? && value.nil?

        existing&.void('Updated by the lab')
        return true if value.nil?

        Observation.create!(person_id: results_obs.person_id, encounter_id: results_obs.encounter_id,
                            order_id: results_obs.order_id, obs_group_id: results_obs.obs_id, concept_id:,
                            location_id: results_obs.location_id, obs_datetime: results_obs.obs_datetime,
                            value_text: value)
        true
      end

      def detail_obs(results_obs, concept_name)
        concept_id = ConceptName.find_by(name: concept_name)&.concept_id
        concept_id && results_obs.children.find { |obs| obs.concept_id == concept_id }
      end

      # nil when the lab recorded nothing, so an emptied set is removed.
      def normalize_culture(culture)
        culture = plain_hash(culture)
        return nil if culture.blank?

        organisms = Array.wrap(culture[:organisms]).map do |organism|
          {
            'name' => organism[:name], 'nlims_code' => organism[:nlims_code],
            'drugs' => Array.wrap(organism[:drugs]).map do |drug|
              plain_hash(drug).to_h.slice('name', 'nlims_code', 'zone', 'mic', 'interpretation')
            end
          }
        end
        return nil if organisms.empty?

        { 'organisms' => organisms }
      end

      def compact_range(range)
        range = plain_hash(range).to_h.slice('lower', 'upper', 'value', 'interpretation')
                     .reject { |_key, value| value.blank? }
        range.presence
      end

      # Hash with indifferent access from a Hash, ActionController::Parameters or nil
      def plain_hash(value)
        value = value.to_unsafe_h if value.respond_to?(:to_unsafe_h)
        (value.is_a?(Hash) ? value : {}).with_indifferent_access
      end

      def parse_json(text)
        return nil if text.blank?

        JSON.parse(text)
      rescue JSON::ParserError
        nil
      end
    end
  end
end
