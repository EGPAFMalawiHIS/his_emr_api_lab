# frozen_string_literal: true

module Lab
  # Search Lab orders.
  module OrdersSearchService
    class << self
      def find_orders(filters)
        extra_filters = pop_filters(filters, :date, :end_date, :status, :visit_id)

        uuid = filters.delete(:patient)
        patient = Patient.find(uuid) if uuid

        filters.merge!(patient_id: patient.id) if patient

        orders = Lab::LabOrder.prefetch_relationships
                              .where(filters)
        orders = orders.order(start_date: :desc) if Order.column_names.include?('start_date')
        orders = orders.order(date_created: :desc) unless Order.column_names.include?('start_date')

        orders = filter_orders_by_status(orders: orders, status: extra_filters[:status])
        orders = filter_orders_by_date(orders: orders, date: extra_filters[:date], end_date: extra_filters[:end_date])
        orders = filter_orders_by_visit_id(orders: orders, visit_id: extra_filters[:visit_id])

        orders.map { |order| Lab::LabOrderSerializer.serialize_order(order) }
      end

      # Orders with at least one test still waiting for its result. An order is
      # not done when its first test is resulted: the lab keeps updating the
      # others (results and statuses), so they must still be checked.
      def find_orders_without_results(patient_id: nil)
        # obs_group_id IS NOT NULL matters: SQL's NOT IN is poisoned by a single
        # NULL in the subquery — `x NOT IN (1, NULL)` is never true for any x,
        # because `x <> NULL` is unknown rather than true/false. Legacy "Lab test
        # result" observations can have a NULL obs_group_id, and one such row
        # would otherwise make every test look resulted.
        results = Lab::LabResult.unscoped
                                .where(voided: 0,
                                       concept_id: ConceptName.where(name: Lab::Metadata::TEST_RESULT_CONCEPT_NAME)
                                                              .select(:concept_id))
                                .where.not(obs_group_id: nil)
        results = results.where(person_id: patient_id) if patient_id

        tests_waiting = Lab::LabTest.unscoped
                                    .where(voided: 0,
                                           concept_id: ConceptName.where(name: Lab::Metadata::TEST_TYPE_CONCEPT_NAME)
                                                                  .select(:concept_id))
                                    .where.not(order_id: nil)
                                    .where.not(obs_id: results.select(:obs_group_id))
        tests_waiting = tests_waiting.where(person_id: patient_id) if patient_id

        query = Lab::LabOrder.where(order_id: tests_waiting.select(:order_id))
        query = query.where(patient_id:) if patient_id

        query
      end

      def filter_orders_by_date(orders:, date: nil, end_date: nil)
        date = date&.to_date
        end_date = end_date&.to_date

        return orders.where('start_date BETWEEN ? AND ?', date, end_date + 1.day) if date && end_date

        return orders.where('start_date BETWEEN ? AND ?', date, date + 1.day) if date

        return orders.where('start_date < ?', end_date + 1.day) if end_date

        orders
      end

      def filter_orders_by_status(orders:, status: nil)
        case status&.downcase
        when 'ordered' then orders.where(concept_id: unknown_concept_id)
        when 'drawn' then orders.where.not(concept_id: unknown_concept_id)
        else orders
        end
      end

      def filter_orders_by_visit_id(orders:, visit_id: nil)
        return orders unless visit_id.present?

        orders.joins(:encounter).where(encounter: { visit_id: visit_id })
      end

      def unknown_concept_id
        ConceptName.find_by_name!('Unknown').concept_id
      end

      def pop_filters(params, *filters)
        filters.each_with_object({}) do |filter, popped_params|
          next unless params.key?(filter)

          popped_params[filter.to_sym] = params.delete(filter)
        end
      end

      def fetch_results(order); end
    end
  end
end
