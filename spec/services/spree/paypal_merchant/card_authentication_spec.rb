# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Spree::PaypalMerchant::CardAuthentication do
  def authentication(liability:, enrollment: nil, status: nil)
    three_d_secure = { 'enrollment_status' => enrollment, 'authentication_status' => status }.compact
    result = { 'liability_shift' => liability, 'three_d_secure' => three_d_secure.presence }.compact
    described_class.new('payment_source' => { 'card' => { 'last_digits' => '1339', 'authentication_result' => result } })
  end

  # PayPal's table of recommended actions:
  # https://developer.paypal.com/docs/checkout/advanced/customize/3d-secure/response-parameters/
  describe '#decline' do
    [
      { enrollment: 'Y', status: 'Y', liability: 'POSSIBLE' },
      { enrollment: 'Y', status: 'A', liability: 'POSSIBLE' },
      { enrollment: 'N', status: nil, liability: 'NO' },
      { enrollment: 'U', status: nil, liability: 'NO' },
      { enrollment: 'B', status: nil, liability: 'NO' }
    ].each do |result|
      it "lets the payment go on for #{result.compact}" do
        expect(authentication(**result).decline).to be_nil
      end
    end

    [
      { enrollment: 'Y', status: 'N', liability: 'NO' },
      { enrollment: 'Y', status: 'R', liability: 'NO' }
    ].each do |result|
      it "refuses the card for #{result}" do
        expect(authentication(**result).decline).to include(failure_kind: :authentication_failed, reason_code: "3DS_#{result[:status]}")
      end
    end

    [
      { enrollment: 'Y', status: 'U', liability: 'UNKNOWN' },
      { enrollment: 'Y', status: 'U', liability: 'NO' },
      { enrollment: 'Y', status: 'C', liability: 'UNKNOWN' },
      { enrollment: 'Y', status: nil, liability: 'NO' },
      { enrollment: 'U', status: nil, liability: 'UNKNOWN' },
      { enrollment: nil, status: nil, liability: 'UNKNOWN' }
    ].each do |result|
      it "asks the buyer to try again for #{result.compact}" do
        expect(authentication(**result).decline).to include(failure_kind: :authentication_required)
      end
    end

    # Not in PayPal's table. A bank that said no is taken at its word.
    [
      { enrollment: 'Y', status: 'R', liability: nil },
      { enrollment: 'Y', status: 'N', liability: 'POSSIBLE' },
      { enrollment: 'Y', status: 'N', liability: 'UNKNOWN' }
    ].each do |result|
      it "refuses the card for #{result.compact}, whatever it says about liability" do
        expect(authentication(**result).decline).to include(failure_kind: :authentication_failed)
      end
    end

    # Not in PayPal's table either: nothing says the store is covered.
    it 'asks the buyer to try again for a liability PayPal has not documented' do
      expect(authentication(enrollment: 'Y', status: 'Y', liability: 'SOMETHING_NEW').decline).to include(failure_kind: :authentication_required)
    end

    it 'names the result for staff' do
      expect(authentication(enrollment: 'Y', status: 'N', liability: 'NO').decline[:reason])
        .to eq("The buyer's bank did not confirm this card payment (3-D Secure: enrollment Y, authentication N, liability shift NO).")
    end

    it 'names what PayPal left out' do
      expect(authentication(liability: 'UNKNOWN').decline)
        .to include(reason: /enrollment none, authentication none, liability shift UNKNOWN/, reason_code: '3DS_NONE')
    end

    # PayPal sends no result when the bank wasn't asked, which is most payments.
    it 'lets a card go on that no bank was asked about' do
      expect(described_class.new('payment_source' => { 'card' => { 'last_digits' => '1111' } }).decline).to be_nil
    end

    it 'lets a result go on that says nothing about liability' do
      expect(described_class.new('payment_source' => { 'card' => { 'authentication_result' => {} } }).decline).to be_nil
    end

    it 'lets a PayPal wallet go on' do
      expect(described_class.new('payment_source' => { 'paypal' => {} }).decline).to be_nil
    end

    it 'lets an order without a payment source go on' do
      expect(described_class.new({}).decline).to be_nil
    end
  end
end
