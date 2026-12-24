# frozen_string_literal: true

require 'spec_helper'
require Spree::PaypalMerchant::Engine.root.join('db/migrate/20261223230000_convert_spree_paypal_checkout_to_paypal_merchant')

# rubocop:disable Rails/SkipsModelValidations -- old class names no longer
# load, so rows are written raw, as Spree's PayPal gem left them.
RSpec.describe ConvertSpreePaypalCheckoutToPaypalMerchant do
  let(:store) { create(:store) }
  let(:order) { create(:order_with_line_items, store: store) }

  # Reads after it come from the database, not the query cache: the suite
  # runs with the cache on, and not every write a migration makes clears it.
  def migrate(direction = :up)
    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(direction) }
  ensure
    ActiveRecord::Base.connection.clear_query_cache
  end

  def type_of(model, id)
    model.unscoped.where(id: id).pick(:type)
  end

  # A gateway as Spree's PayPal gem saves one: the client ID among the secret
  # settings, and the ID of the webhook it registered in the plain ones.
  def make_old(gateway, preferences: { test_mode: true, webhook_id: 'WEBHOOK-1' },
               secret_preferences: { client_id: 'CLIENT-1', client_secret: 'SECRET-1' })
    gateway.update_columns(preferences: preferences, secret_preferences: secret_preferences)
    gateway.update_column(:type, 'SpreePaypalCheckout::Gateway')
    gateway.id
  end

  def old_gateway(**settings)
    make_old(create(:paypal_merchant_gateway, store: store), **settings)
  end

  def converted(id)
    Spree::PaymentMethod.unscoped.find(id)
  end

  context "when switching from Spree's PayPal gem" do
    # Built with this gem's classes, which still load, then given the old names.
    let!(:gateway) { create(:paypal_merchant_gateway, store: store) }
    let!(:source) { create(:paypal_merchant_payment_source, payment_method: gateway) }
    let!(:session) { create(:paypal_merchant_payment_session, payment_method: gateway) }
    let!(:payment) do
      create(:payment, order: order, payment_method: gateway, source: source, amount: 10,
                       response_code: 'PAYPAL-ORDER-1', metadata: { 'paypal_capture_id' => 'CAPTURE-1' })
    end
    let(:gateway_id) { gateway.id }
    let!(:payment_before) { Spree::Payment.unscoped.where(id: payment.id).pick(*Spree::Payment.column_names) }

    before do
      make_old(gateway)
      source.update_column(:type, 'SpreePaypalCheckout::PaymentSources::Paypal')
      session.update_column(:type, 'Spree::PaymentSessions::PaypalCheckout')
    end

    it 'converts the gateway, the payment source and the payment session to this gem' do
      migrate

      expect([type_of(Spree::PaymentMethod, gateway_id), type_of(Spree::PaymentSource, source.id),
              type_of(Spree::PaymentSession, session.id)])
        .to eq(['Spree::PaypalMerchant::Gateway', 'Spree::PaypalMerchant::PaymentSources::Paypal',
                'Spree::PaymentSessions::PaypalMerchant'])
    end

    it 'keeps the keys and the test mode' do
      migrate

      gateway = converted(gateway_id)
      expect([gateway.preferred_client_id, gateway.preferred_client_secret, gateway.preferred_test_mode])
        .to eq(['CLIENT-1', 'SECRET-1', true])
    end

    it 'verifies webhooks with the one Spree’s gem registered' do
      migrate

      gateway = converted(gateway_id)
      expect([gateway.preferred_webhook_secret, gateway.preferences.key?(:webhook_id)]).to eq(['WEBHOOK-1', false])
    end

    it 'leaves the payment exactly as it was' do
      migrate

      expect(Spree::Payment.unscoped.where(id: payment.id).pick(*Spree::Payment.column_names)).to eq(payment_before)
    end

    it 'leaves the rows as this gem’s on rollback' do
      migrate
      migrate(:down)

      expect(type_of(Spree::PaymentMethod, gateway_id)).to eq('Spree::PaypalMerchant::Gateway')
    end
  end

  it 'keeps settings already made in this gem' do
    id = old_gateway(preferences: { client_id: 'OURS', webhook_secret: 'OURS-WH', webhook_id: 'WEBHOOK-1' })
    migrate

    gateway = converted(id)
    expect([gateway.preferred_client_id, gateway.preferred_webhook_secret]).to eq(%w[OURS OURS-WH])
  end

  it 'converts a gateway with no secret settings and no webhook' do
    id = old_gateway(preferences: { test_mode: true }, secret_preferences: nil)
    migrate

    gateway = converted(id)
    expect([gateway.class, gateway.preferred_client_id.presence, gateway.preferred_webhook_secret.presence])
      .to eq([Spree::PaypalMerchant::Gateway, nil, nil])
  end

  # What a process without the app's encryption keys reads from the secret
  # settings: the stored envelope, not the settings.
  it "stops, changing nothing, when Spree's gem's secret settings can't be read" do
    id = old_gateway(secret_preferences: nil)
    ActiveRecord::Base.connection.execute(<<~SQL.squish)
      UPDATE spree_payment_methods SET secret_preferences = '{"p":"c2VjcmV0","h":{"iv":"aXY="}}' WHERE id = #{id}
    SQL

    expect { migrate }.to raise_error(/secret settings/i)
    expect(type_of(Spree::PaymentMethod, id)).to eq('SpreePaypalCheckout::Gateway')
  end

  context 'when Spree’s gem left a deleted method last in the store’s list' do
    before do
      id = old_gateway
      Spree::PaymentMethod.unscoped.where(id: id).update_all(deleted_at: Time.current, position: 99)
    end

    it 'reproduces the fault: no payment method can be added' do
      expect { create(:check_payment_method, store: store) }.to raise_error(ActiveRecord::SubclassNotFound)
    end

    it 'lets a payment method be added once converted' do
      migrate

      expect(create(:check_payment_method, store: store)).to be_persisted
    end
  end

  context 'when the shop already uses this gem' do
    let!(:gateway) { create(:paypal_merchant_gateway, store: store, preferences: { client_id: 'C', client_secret: 'S', webhook_secret: 'W' }) }
    let!(:source) { create(:paypal_merchant_payment_source, payment_method: gateway) }
    let!(:session) { create(:paypal_merchant_payment_session, payment_method: gateway) }
    let!(:payment) do
      create(:payment, order: order, payment_method: gateway, source: source, amount: 10,
                       response_code: 'PAYPAL-ORDER-2', metadata: { 'paypal_capture_id' => 'CAPTURE-2' })
    end

    def rows
      [Spree::PaymentMethod, Spree::PaymentSource, Spree::PaymentSession, Spree::Payment].map do |model|
        model.unscoped.order(:id).pluck(*model.column_names)
      end
    end

    it 'changes nothing: no method, source, session or payment' do
      before = rows
      migrate

      expect(rows).to eq(before)
    end
  end

  context 'when Spree’s PayPal gem is still installed' do
    let!(:gateway_id) { old_gateway }

    before { stub_const('SpreePaypalCheckout::Gateway', Class.new) }

    it 'stops and changes nothing, saying to remove that gem first' do
      expect { migrate }.to raise_error(/remove.*spree_paypal_checkout/i)
      expect(type_of(Spree::PaymentMethod, gateway_id)).to eq('SpreePaypalCheckout::Gateway')
    end
  end
end
# rubocop:enable Rails/SkipsModelValidations
