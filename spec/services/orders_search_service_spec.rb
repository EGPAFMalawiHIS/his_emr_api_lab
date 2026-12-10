# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Lab::OrdersSearchService do
  describe '.find_orders_without_results' do
    let(:patient) { create(:patient) }
    let(:encounter) { create(:encounter, patient:) }
    let(:order_type) { create(:order_type, name: Lab::Metadata::ORDER_TYPE_NAME) }
    let(:test_type) { create(:concept_name, name: Lab::Metadata::TEST_TYPE_CONCEPT_NAME) }
    let(:test_result) { create(:concept_name, name: Lab::Metadata::TEST_RESULT_CONCEPT_NAME) }

    def lab_order(accession_number)
      create(:order, order_type:, encounter:, patient:, start_date: Date.today, accession_number:)
    end

    def lab_test(order)
      create(:observation, encounter:, person_id: patient.patient_id, order:, concept_id: test_type.concept_id,
                           value_coded: create(:concept_name).concept_id)
    end

    def result_for(test)
      create(:observation, encounter:, person_id: patient.patient_id, order: test.order,
                           concept_id: test_result.concept_id, obs_group_id: test.obs_id)
    end

    def found(patient_id: patient.patient_id)
      described_class.find_orders_without_results(patient_id:).pluck(:order_id)
    end

    it 'finds an order none of whose tests has a result' do
      order = lab_order('XKCH1')
      lab_test(order)

      expect(found).to include(order.order_id)
    end

    # The lab results one test (LFT) while another (a culture) is still running;
    # the order must still be checked for the culture.
    it 'keeps an order whose other tests are still waiting for results' do
      order = lab_order('XKCH2')
      result_for(lab_test(order))
      lab_test(order)

      expect(found).to include(order.order_id)
    end

    it 'leaves out an order whose tests all have results' do
      order = lab_order('XKCH3')
      2.times { result_for(lab_test(order)) }

      expect(found).not_to include(order.order_id)
    end

    it 'ignores voided results and voided tests' do
      waiting = lab_order('XKCH4')
      result_for(lab_test(waiting)).update_columns(voided: 1)
      done = lab_order('XKCH5')
      result_for(lab_test(done))
      lab_test(done).update_columns(voided: 1)

      expect(found).to include(waiting.order_id)
      expect(found).not_to include(done.order_id)
    end

    # A legacy result without obs_group_id must not hide every other order (SQL NOT IN with a NULL).
    it 'is not thrown off by a result that belongs to no test' do
      order = lab_order('XKCH6')
      lab_test(order)
      create(:observation, encounter:, person_id: patient.patient_id, concept_id: test_result.concept_id,
                           obs_group_id: nil)

      expect(found).to include(order.order_id)
    end
  end
end
