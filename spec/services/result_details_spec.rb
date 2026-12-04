# frozen_string_literal: true

require 'rails_helper'

# Details the lab system prints with its results: units, reference ranges,
# rejection reasons, remarks and culture/AST.
describe Lab::ResultDetails do
  let(:patient) { create(:patient) }
  let(:encounter) { create(:encounter, patient:) }
  let(:indicator) { add_catalogue_attributes(create(:concept_name, name: 'Alanine Aminotransferase')) }
  let(:test_type) { add_catalogue_attributes(create(:concept_name, name: 'Liver Function Tests')) }
  let(:order) do
    create(:order, order_type: create(:order_type, name: Lab::Metadata::ORDER_TYPE_NAME), encounter:, patient:,
                   start_date: Date.today, accession_number: 'XNSY26C99')
  end
  let(:test) do
    create(:observation, encounter:, person_id: patient.patient_id, order:,
                         concept_id: create(:concept_name, name: Lab::Metadata::TEST_TYPE_CONCEPT_NAME).concept_id,
                         value_coded: test_type.concept_id)
  end
  let(:culture) do
    { 'organisms' => [{ 'name' => 'Streptococcus pneumoniae', 'nlims_code' => 'NLIMS_ORG_0003_MWI',
                        'drugs' => [{ 'name' => 'Amoxicillin/Clavulanate', 'nlims_code' => 'NLIMS_DRG_0001_MWI',
                                      'zone' => '2', 'mic' => nil, 'interpretation' => 'R - Resistant' }] }] }
  end

  before do
    create(:encounter_type, name: Lab::Metadata::ENCOUNTER_TYPE_NAME)
    create(:concept_name, name: Lab::Metadata::TEST_RESULT_CONCEPT_NAME)
    create(:concept_name, name: Lab::Metadata::LAB_RESULT_REMARKS_CONCEPT_NAME)
    create(:concept_name, name: Lab::Metadata::ANTIMICROBIAL_SUSCEPTIBILITY_CONCEPT_NAME)
    create(:concept_name, name: Lab::Metadata::TEST_METHOD_CONCEPT_NAME)
  end

  def save_result(measure_extras = {}, **test_details)
    Lab::ResultsService.create_results(
      test.obs_id,
      { provider_id: create(:user).person_id, date: Date.today.to_s,
        measures: [{ indicator: { concept_id: indicator.concept_id }, value: '48', value_type: 'numeric',
                     value_modifier: '=' }.merge(measure_extras)] }.merge(test_details).with_indifferent_access
    )
  end

  def serialized_test
    Lab::LabOrderSerializer.serialize_order(Lab::LabOrder.find(order.order_id))[:tests].first
  end

  describe 'units and reference ranges' do
    it 'keeps them with the measure and flags a result above the range' do
      save_result({ unit: 'U/L', reference_range: { lower: 0.0, upper: 37.0 } })

      measure = serialized_test[:result].first
      expect(measure).to include(unit: 'U/L', reference_range: { 'lower' => 0.0, 'upper' => 37.0 }, abnormal: 'H')
    end

    it 'leaves measures without them as they were' do
      save_result

      expect(serialized_test[:result].first.keys).not_to include(:unit, :reference_range, :abnormal)
    end
  end

  describe 'remarks and culture' do
    it 'shows them on the test, not as measures' do
      save_result(remarks: 'Repeat sample advised', culture:)

      serialized = serialized_test
      expect(serialized[:remarks]).to eq('Repeat sample advised')
      expect(serialized[:culture]).to eq(culture)
      expect(serialized[:result].map { |measure| measure[:indicator][:concept_id] }).to eq([indicator.concept_id])
    end
  end

  describe '.apply_from_nlims' do
    let(:nlims_tests) do
      [{ 'test_type' => { 'name' => 'Liver Function Tests' },
         'test_results' => [{ 'measure' => { 'name' => 'Alanine Aminotransferase' },
                              'result' => { 'value' => '48', 'unit' => 'U/L',
                                            'reference_range' => { 'lower' => 0.0, 'upper' => 37.0 } } }],
         'remarks' => 'Repeat sample advised',
         'culture' => culture }]
    end

    # Results imported before ranges were sent, or AST the lab changed later.
    it 'adds the details to results already saved' do
      save_result

      expect(described_class.apply_from_nlims(order.order_id, nlims_tests)).to be(true)

      serialized = serialized_test
      expect(serialized[:result].first).to include(unit: 'U/L', abnormal: 'H')
      expect(serialized[:culture]).to eq(culture)
      expect(serialized[:remarks]).to eq('Repeat sample advised')
    end

    it 'reports no change the second time' do
      save_result
      described_class.apply_from_nlims(order.order_id, nlims_tests)

      expect(described_class.apply_from_nlims(order.order_id, nlims_tests)).to be(false)
    end

    it 'removes culture the lab deleted' do
      save_result(culture:)

      nlims_tests.first['culture'] = { 'organisms' => [] }
      described_class.apply_from_nlims(order.order_id, nlims_tests)

      expect(serialized_test).not_to have_key(:culture)
    end

    it 'skips tests that have no results yet' do
      test

      expect(described_class.apply_from_nlims(order.order_id, nlims_tests)).to be(false)
    end
  end

  describe 'rejection reasons on statuses' do
    let(:status_obs) do
      create(:observation, encounter:, person_id: patient.patient_id, obs_group_id: test.obs_id,
                           concept_id: create(:concept_name, name: 'Lab Test Status').concept_id,
                           value_text: 'test-rejected',
                           comments: { 'first_name' => 'petros', 'last_name' => 'kayange' }.to_json)
    end
    let(:trail) do
      { 'status' => 'test-rejected', 'status_reason' => 'Sample haemolysed', 'person_talked_to' => 'Nurse Banda',
        'updated_by' => { 'first_name' => 'petros', 'last_name' => 'kayange' } }
    end

    it 'keeps the reason beside who set the status' do
      expect(described_class.status_by(trail)).to eq('first_name' => 'petros', 'last_name' => 'kayange',
                                                     'status_reason' => 'Sample haemolysed',
                                                     'person_talked_to' => 'Nurse Banda')
    end

    # IBLIS attaches the reason after creating the status.
    it 'adds a reason that arrived after the status was recorded' do
      expect(described_class.fill_status_reason(status_obs, described_class.status_by(trail))).to be(true)

      updated_by, rejection = described_class.read_status(status_obs.reload.comments)
      expect(updated_by).to eq('first_name' => 'petros', 'last_name' => 'kayange')
      expect(rejection).to eq('status_reason' => 'Sample haemolysed', 'person_talked_to' => 'Nurse Banda')
    end

    it 'serializes the reason apart from updated_by' do
      status_obs.update_columns(comments: described_class.status_by(trail).to_json)

      status = serialized_test[:test_status_trail].first
      expect(status).to include(status: 'test-rejected', status_reason: 'Sample haemolysed',
                                updated_by: { 'first_name' => 'petros', 'last_name' => 'kayange' })
    end
  end
end
