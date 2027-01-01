# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Spree::PaypalMerchant::Gateway::PaymentSessions do
  def fixture(name)
    JSON.parse(File.read(Spree::PaypalMerchant::Engine.root.join("spec/fixtures/#{name}.json")))
  end

  # A PayPal order as the SDK returns it.
  def paypal_response(data)
    order = instance_double(PaypalServerSdk::Order, id: data['id'], status: data['status'], as_json: data)
    instance_double(PaypalServerSdk::ApiResponse, data: order)
  end

  # The captured order fixture for the cart's total, with its capture at the
  # given status. The payment records the amount PayPal captured. A card
  # capture carries the card processor's response code.
  def captured_order(capture_status, processor_code: nil)
    fixture('captured_paypal_order').tap do |data|
      total = format('%.2f', cart.total)
      data['purchase_units'][0]['amount']['value'] = total
      capture = data['purchase_units'][0]['payments']['captures'][0]
      capture.merge!('status' => capture_status, 'amount' => { 'currency_code' => 'USD', 'value' => total })
      capture['processor_response'] = { 'response_code' => processor_code } if processor_code
    end
  end

  def paypal_api_error(status_code)
    PaypalServerSdk::APIException.new("PayPal returned #{status_code}", double(status_code: status_code))
  end

  # An error as the SDK raises it for a PayPal error body naming an issue.
  def paypal_issue_error(status_code, issue)
    body = { name: 'UNPROCESSABLE_ENTITY', message: 'The requested action could not be performed.', details: [{ issue: issue }] }
    PaypalServerSdk::ErrorException.new('Unprocessable', double(status_code: status_code, raw_body: body.to_json))
  end

  # A PayPal error body with no message of its own, only issue descriptions:
  # the SDK's error then has a nil message.
  def paypal_error_without_message(status_code, description)
    body = { name: 'UNPROCESSABLE_ENTITY', details: [{ issue: 'INSTRUMENT_DECLINED', description: description }] }
    PaypalServerSdk::ErrorException.new('Unprocessable', double(status_code: status_code, raw_body: body.to_json))
  end

  # What the SDK raises for a PayPal server error whose body is not JSON (an
  # HTML error page): building its error fails before an APIException exists.
  def unreadable_paypal_answer
    PaypalServerSdk::ErrorException.new('Bad gateway', double(status_code: 502, raw_body: '<html>Bad gateway</html>'))
  rescue TypeError => e
    e
  end

  # Read from the database: the cart factory leaves `cart.payments` loaded,
  # so the association would not see a payment created through another copy.
  def payments_on_cart
    Spree::Payment.where(cart: cart)
  end

  # From Spree 6.1, failing a session keeps a declined attempt as a failed
  # payment (spree/spree@5411f07).
  def spree_records_declines?
    Gem::Version.new(Spree.version) >= Gem::Version.new('6.1.0')
  end

  # What a declined session leaves on the cart: from 6.1 one failed payment
  # carrying PayPal's reason, before 6.1 none.
  def expect_declined_attempt(**attributes)
    if spree_records_declines?
      payment = payments_on_cart.sole
      reason = payment.metadata[Spree::Payment::GATEWAY_PROCESSING_ERRORS_METADATA_KEY]
      expect([payment.status, payment.failure_kind, reason]).to match(['failed', *attributes.values_at(:failure_kind, :reason)])
    else
      expect(payments_on_cart).to be_empty
    end
  end

  let(:store) { create(:store) }
  let(:gateway) { create(:paypal_merchant_gateway, store: store) }
  let(:customer) { create(:user) }
  let(:cart) { create(:cart_with_line_items, store: store, customer: customer) }
  let(:orders_api) { instance_double(PaypalServerSdk::OrdersController) }

  before do
    allow(gateway).to receive(:client).and_return(instance_double(PaypalServerSdk::Client, orders: orders_api))
  end

  describe '#create_payment_session' do
    before do
      # The presenter builds the real request; its own spec covers the payload.
      allow(Spree::PaypalMerchant::OrderPresenter).to receive(:new).and_call_original
      allow(orders_api).to receive(:create_order).and_return(paypal_response(fixture('paypal_order')))
      allow(gateway).to receive(:generate_client_token).and_return('test-client-token')
    end

    it 'asks PayPal for the whole total, with a breakdown that adds up to it' do
      gateway.create_payment_session(order: cart)

      expect(orders_api).to have_received(:create_order) do |request|
        amount = request['body'].purchase_units[0].amount
        charges = %i[item_total shipping handling tax_total].sum { |field| (amount.breakdown.public_send(field)&.value || 0).to_d }
        discounts = %i[shipping_discount discount].sum { |field| (amount.breakdown.public_send(field)&.value || 0).to_d }

        expect([amount.value.to_d, charges - discounts]).to eq([cart.total, cart.total])
      end
    end

    it 'persists a payment session' do
      expect do
        gateway.create_payment_session(order: cart)
      end.to change(Spree::PaymentSessions::PaypalMerchant, :count).by(1)
    end

    it 'gives the session to the cart' do
      expect(gateway.create_payment_session(order: cart).cart).to eq(cart)
    end

    it 'leaves the session without an order' do
      expect(gateway.create_payment_session(order: cart).order).to be_nil
    end

    it 'records the cart customer on the session' do
      expect(gateway.create_payment_session(order: cart).customer).to eq(customer)
    end

    it 'keys the session on the PayPal order id' do
      expect(gateway.create_payment_session(order: cart).external_id).to eq('9DP54594E6135602P')
    end

    it 'sends the cart to PayPal for the amount due' do
      gateway.create_payment_session(order: cart)

      expect(Spree::PaypalMerchant::OrderPresenter).to have_received(:new)
        .with(cart, amount: cart.total_minus_store_credits, express: false, no_shipping: false, always_request_3d_secure: false,
                    statement_name: nil)
    end

    it "sends the store's name for the buyer's card statement when the store turned it on" do
      gateway.preferred_store_name_on_statements = true
      gateway.create_payment_session(order: cart)

      expect(Spree::PaypalMerchant::OrderPresenter).to have_received(:new)
        .with(cart, hash_including(statement_name: cart.store.name))
    end

    it 'keeps the keys the storefront reads in external_data' do
      session = gateway.create_payment_session(order: cart)

      expect(session.external_data).to include(
        'id' => '9DP54594E6135602P',
        'status' => 'CREATED',
        'client_token' => 'test-client-token',
        'enable_apple_pay' => true,
        'enable_card_fields' => true
      )
    end

    it "gives the storefront the client id to load PayPal's SDK with" do
      gateway.preferred_client_id = 'sandbox-client-id'

      session = gateway.create_payment_session(order: cart)

      expect(session.external_data['client_id']).to eq('sandbox-client-id')
    end

    it 'creates an express order for an express session' do
      session = gateway.create_payment_session(order: cart, external_data: { 'express' => true })

      expect(Spree::PaypalMerchant::OrderPresenter).to have_received(:new).with(cart, hash_including(express: true, no_shipping: false))
      expect(session.reload.express?).to be(true)
    end

    it 'creates a normal order by default' do
      session = gateway.create_payment_session(order: cart)

      expect(Spree::PaypalMerchant::OrderPresenter).to have_received(:new).with(cart, hash_including(express: false, no_shipping: false))
      expect(session.reload.express?).to be(false)
    end

    it 'reads the express flag under a symbol key' do
      gateway.create_payment_session(order: cart, external_data: { express: true })

      expect(Spree::PaypalMerchant::OrderPresenter).to have_received(:new).with(cart, hash_including(express: true, no_shipping: false))
    end

    it 'reads the express flag as the Store API passes it' do
      gateway.create_payment_session(order: cart, external_data: ActionController::Parameters.new('express' => true).permit(:express))

      expect(Spree::PaypalMerchant::OrderPresenter).to have_received(:new).with(cart, hash_including(express: true, no_shipping: false))
    end

    it 'stores no shipping flag for an express session on a cart that ships' do
      session = gateway.create_payment_session(order: cart, external_data: { 'express' => true })

      expect(session.reload.external_data).not_to have_key('shipping')
    end

    context 'when the cart is download-only' do
      let(:cart) { create_digital_cart(store: store, customer: customer) }

      it 'records that an express session asked PayPal for no address' do
        session = gateway.create_payment_session(order: cart, external_data: { 'express' => true })

        expect(session.reload.external_data.values_at('express', 'shipping')).to eq([true, false])
      end

      it 'tells PayPal an express order has nothing to ship' do
        gateway.create_payment_session(order: cart, external_data: { 'express' => true })

        expect(orders_api).to have_received(:create_order) do |request|
          body = request['body']
          expect([body.payment_source.paypal.experience_context.shipping_preference, body.purchase_units[0].shipping])
            .to eq([PaypalServerSdk::PaypalWalletContextShippingPreference::NO_SHIPPING, nil])
        end
      end

      it 'stores no shipping flag for a session that is not express' do
        session = gateway.create_payment_session(order: cart)

        expect(session.reload.external_data).not_to have_key('shipping')
      end
    end

    it 'stores nothing else the client sends' do
      captured = { 'purchase_units' => [{ 'payments' => { 'captures' => [{ 'id' => 'FAKE', 'status' => 'COMPLETED' }] } }] }

      session = gateway.create_payment_session(order: cart, external_data: captured.merge('express' => true))

      expect(session.reload.paypal_capture).to be_nil
    end

    context 'when the cart belongs to a guest' do
      let(:cart) { create(:cart_with_line_items, store: store) }

      it 'creates a session with no customer' do
        session = gateway.create_payment_session(order: cart)

        expect(session).to have_attributes(persisted?: true, customer: nil)
      end
    end

    context 'when card fields are disabled' do
      before { gateway.preferred_enable_card_fields = false }

      it 'does not request a client token' do
        gateway.create_payment_session(order: cart)

        expect(gateway).not_to have_received(:generate_client_token)
      end

      it 'tells the storefront card fields are off' do
        session = gateway.create_payment_session(order: cart)

        expect(session.external_data['enable_card_fields']).to be false
      end

      it 'stores no client token' do
        session = gateway.create_payment_session(order: cart)

        expect(session.external_data).not_to have_key('client_token')
      end
    end

    describe 'always asking the bank to confirm a card (3-D Secure)' do
      def verification_sent(external_data = {})
        gateway.create_payment_session(order: cart, external_data: external_data)
        body = nil
        expect(orders_api).to(have_received(:create_order) { |request| body = request['body'] })
        body.payment_source.as_json.dig('card', 'attributes', 'verification', 'method')
      end

      it 'is left to PayPal by default' do
        expect(verification_sent).to be_nil
      end

      context 'when the store turned it on' do
        before { gateway.preferred_always_request_3d_secure = true }

        it 'asks for it on a card session' do
          expect(verification_sent).to eq('SCA_ALWAYS')
        end

        it 'asks for nothing on an express session' do
          expect(verification_sent('express' => true)).to be_nil
        end

        it 'asks for nothing when the method takes no cards' do
          gateway.preferred_enable_card_fields = false

          expect(verification_sent).to be_nil
        end
      end
    end

    context 'when the client token cannot be generated' do
      before { allow(gateway).to receive(:generate_client_token).and_return(nil) }

      it 'still creates the session without a client token' do
        session = gateway.create_payment_session(order: cart)

        expect(session.external_data).not_to have_key('client_token')
      end
    end

    context 'when a gift card or store credit covers part of the cart' do
      let(:amount_due) { cart.total - 4 }

      before { allow(cart).to receive(:total_minus_store_credits).and_return(amount_due) }

      it 'asks PayPal for only the amount due' do
        gateway.create_payment_session(order: cart)

        expect(orders_api).to have_received(:create_order) do |request|
          expect(request['body'].purchase_units[0].amount.value.to_d).to eq(amount_due)
        end
      end

      it 'sets the session amount to the amount due' do
        expect(gateway.create_payment_session(order: cart).amount).to eq(amount_due)
      end
    end

    context 'when nothing is due' do
      it 'raises a gateway error' do
        expect do
          gateway.create_payment_session(order: cart, amount: 0)
        end.to raise_error(Spree::Core::GatewayError)
      end

      it 'does not create a PayPal order' do
        expect { gateway.create_payment_session(order: cart, amount: 0) }.to raise_error(Spree::Core::GatewayError)

        expect(orders_api).not_to have_received(:create_order)
      end
    end

    %w[on_dispatch manual].each do |capture_method|
      context "when the gateway itself is set to capture #{capture_method}" do
        before { gateway.update!(capture_method: capture_method) }

        it 'raises a gateway error' do
          expect do
            gateway.create_payment_session(order: cart)
          end.to raise_error(Spree::Core::GatewayError, /captures at checkout/)
        end

        it 'does not create a PayPal order' do
          expect { gateway.create_payment_session(order: cart) }.to raise_error(Spree::Core::GatewayError)

          expect(orders_api).not_to have_received(:create_order)
        end
      end
    end

    context 'when the gateway is explicitly set to capture at checkout' do
      before { gateway.update!(capture_method: 'checkout') }

      it 'creates the session' do
        expect(gateway.create_payment_session(order: cart)).to be_persisted
      end
    end

    # A store-wide default must not switch PayPal off: it always captures at checkout.
    context 'when only the store defaults to capture on dispatch' do
      before { store.update!(preferred_capture_method: 'on_dispatch') }

      it 'creates the session' do
        expect(gateway.create_payment_session(order: cart)).to be_persisted
      end
    end

    context 'when the cart has an open PayPal session' do
      let!(:open_session) { create(:paypal_merchant_payment_session, cart: cart, payment_method: gateway) }

      before { allow(orders_api).to receive(:get_order).and_return(paypal_response(fixture('paypal_order'))) }

      it 'cancels the open session' do
        gateway.create_payment_session(order: cart)

        expect(open_session.reload).to be_canceled
      end

      it 'creates a new pending session' do
        session = gateway.create_payment_session(order: cart)

        expect(session).to have_attributes(persisted?: true, status: 'pending')
      end
    end

    context 'when the cart has a failed PayPal session' do
      let!(:failed_session) { create(:paypal_merchant_payment_session, cart: cart, payment_method: gateway, status: 'failed') }

      before { allow(orders_api).to receive(:get_order).and_return(paypal_response(fixture('paypal_order'))) }

      it 'cancels the failed session' do
        gateway.create_payment_session(order: cart)

        expect(failed_session.reload).to be_canceled
      end
    end

    context 'when the cart already has a completed PayPal session' do
      before { create(:completed_paypal_merchant_payment_session, cart: cart, payment_method: gateway) }

      it 'raises a gateway error' do
        expect do
          gateway.create_payment_session(order: cart)
        end.to raise_error(Spree::Core::GatewayError)
      end

      it 'does not create a PayPal order' do
        expect { gateway.create_payment_session(order: cart) }.to raise_error(Spree::Core::GatewayError)

        expect(orders_api).not_to have_received(:create_order)
      end
    end

    context 'when an open session has already been paid at PayPal' do
      let!(:open_session) { create(:paypal_merchant_payment_session, cart: cart, payment_method: gateway) }

      before { allow(orders_api).to receive(:get_order).and_return(paypal_response(captured_order('COMPLETED'))) }

      it 'raises a gateway error and leaves the session open' do
        expect { gateway.create_payment_session(order: cart) }.to raise_error(Spree::Core::GatewayError)

        expect(open_session.reload).to be_pending
      end
    end

    context 'when PayPal cannot be reached about an open session' do
      let!(:open_session) { create(:paypal_merchant_payment_session, cart: cart, payment_method: gateway) }

      before { allow(orders_api).to receive(:get_order).and_raise(Faraday::TimeoutError) }

      it 'raises a gateway error and leaves the session open' do
        expect { gateway.create_payment_session(order: cart) }.to raise_error(Spree::Core::GatewayError, /connection error/)

        expect(open_session.reload).to be_pending
      end
    end

    context 'when PayPal sends a server error that is not JSON' do
      before { allow(orders_api).to receive(:create_order).and_raise(unreadable_paypal_answer) }

      it 'raises a gateway error saying PayPal sent an answer that could not be read' do
        expect { gateway.create_payment_session(order: cart) }.to raise_error(Spree::Core::GatewayError, /could not be read/)
      end
    end

    # The SDK's error has a nil message when PayPal's body carries none.
    context 'when PayPal refuses the order with issue descriptions only' do
      before { allow(orders_api).to receive(:create_order).and_raise(paypal_error_without_message(422, 'The order was refused')) }

      it "raises a gateway error with PayPal's description" do
        expect { gateway.create_payment_session(order: cart) }.to raise_error(Spree::Core::GatewayError, 'PayPal API error: The order was refused')
      end
    end

    context 'when the cart has an open session for another payment method' do
      let(:other_gateway) { create(:paypal_merchant_gateway, store: store) }
      let!(:other_session) { create(:paypal_merchant_payment_session, cart: cart, payment_method: other_gateway) }

      it 'leaves that session alone' do
        gateway.create_payment_session(order: cart)

        expect(other_session.reload).to be_pending
      end
    end
  end

  describe '#update_payment_session' do
    let(:storefront_keys) { { 'client_token' => 'test-client-token', 'enable_apple_pay' => true, 'enable_card_fields' => true } }
    let(:stored_data) { fixture('paypal_order').merge(storefront_keys) }
    let(:payment_session) do
      create(:paypal_merchant_payment_session, cart: cart, payment_method: gateway, amount: cart.total, external_data: stored_data)
    end

    def update(**attributes)
      gateway.update_payment_session(payment_session: payment_session, **attributes)
    end

    # The PayPal order keeps its amount, and the payment would record the new one.
    context 'when the amount differs from the session amount' do
      it 'raises a gateway error telling the caller to create a new session' do
        expect { update(amount: cart.total + 10) }.to raise_error(Spree::Core::GatewayError, /create a new payment session/)
      end

      it 'leaves the session amount as it was' do
        expect { update(amount: cart.total + 10) }.to raise_error(Spree::Core::GatewayError)

        expect(payment_session.reload.amount).to eq(cart.total)
      end

      it 'refuses a lower amount too' do
        expect { update(amount: cart.total - 1) }.to raise_error(Spree::Core::GatewayError)
      end

      it 'does not call PayPal' do
        expect { update(amount: cart.total + 10) }.to raise_error(Spree::Core::GatewayError)

        expect(gateway).not_to have_received(:client)
      end
    end

    it 'accepts the amount the session already has, as the API sends it' do
      expect { update(amount: format('%.2f', cart.total)) }.not_to raise_error
    end

    it 'accepts no amount' do
      expect { update(amount: nil) }.not_to raise_error
    end

    # The gem writes every key the storefront reads, and PayPal's order is
    # what settlement reads, so nothing a client sends is stored.
    context 'when the client sends external_data' do
      let(:client_data) do
        {
          'id' => 'OTHER-ORDER',
          'status' => 'COMPLETED',
          'purchase_units' => [{ 'payments' => { 'captures' => [{ 'id' => 'FAKE', 'status' => 'COMPLETED' }] } }],
          'payment_source' => { 'paypal' => { 'account_id' => 'SOMEONE-ELSE' } },
          'client_token' => 'client-chosen',
          'enable_card_fields' => false
        }
      end

      it 'stores none of it' do
        update(external_data: client_data)

        expect(payment_session.reload.external_data).to eq(stored_data)
      end

      it 'leaves the session with no capture' do
        update(external_data: client_data)

        expect(payment_session.reload.paypal_capture).to be_nil
      end
    end

    # The buyer changes the address or the delivery in PayPal's popup, the
    # storefront changes the cart to match, and the PayPal order follows the
    # cart. Nothing in it comes from the client.
    context 'when the session is express' do
      # Delivery at 10.00, selected, on the cart's one fulfillment. The
      # factory's delivery method delivers for the default store only.
      let(:cart) { create(:cart_ready_for_delivery, customer: customer) }
      let(:store) { cart.store }
      let(:stored_data) { fixture('paypal_order').merge(storefront_keys, 'express' => true) }
      let(:due) { cart.total_minus_store_credits }
      # The session was created for an earlier address, which cost less to deliver to.
      let(:earlier_amount) { due - 5 }
      let(:delivery_rate) { cart.fulfillments.sole.delivery_rates.sole }
      let(:amount_path) { "/purchase_units/@reference_id=='default'/amount" }
      let(:options_path) { "/purchase_units/@reference_id=='default'/shipping/options" }
      let(:patch_requests) { [] }

      before do
        payment_session.update!(amount: earlier_amount)
        allow(orders_api).to receive(:patch_order) { |request| patch_requests << request }
      end

      # The operations PayPal was sent, as plain values.
      def sent_operations
        patch_requests.sole['body'].map { |patch| [patch.op, patch.path] }
      end

      def sent_value(path)
        patch_requests.sole['body'].find { |patch| patch.path == path }.value
      end

      it "patches the PayPal order with the cart's amount and delivery options" do
        update

        expect([patch_requests.sole['id'], sent_operations, payment_session.reload.amount])
          .to eq([payment_session.external_id, [['replace', amount_path], ['add', options_path]], due])
      end

      it 'sends the amount the cart owes, with its breakdown' do
        update

        expect([sent_value(amount_path).value, sent_value(amount_path).breakdown&.shipping&.value]).to eq([format('%.2f', due), '10.00'])
      end

      it "offers the cart's delivery rates, keyed on their delivery methods" do
        update

        expect(sent_value(options_path).map { |option| [option.id, option.selected, option.amount.value] })
          .to eq([[delivery_rate.delivery_method.prefixed_id, true, '10.00']])
      end

      it 'accepts the amount the cart owes, as the API sends it' do
        update(amount: format('%.2f', due))

        expect(payment_session.reload.amount).to eq(due)
      end

      it 'refuses an amount the cart does not owe' do
        expect { update(amount: due + 1) }.to raise_error(Spree::Core::GatewayError, /create a new payment session/)

        expect(orders_api).not_to have_received(:patch_order)
      end

      it 'leaves the session amount as it was after a refusal' do
        expect { update(amount: due + 1) }.to raise_error(Spree::Core::GatewayError)

        expect(payment_session.reload.amount).to eq(earlier_amount)
      end

      # PayPal checks the selected option against the breakdown's shipping, so
      # the presenter offers none here; the cart still delivers.
      context "when the cart's delivery cannot be offered as a choice" do
        before { delivery_rate.update_columns(cost: 12) } # rubocop:disable Rails/SkipsModelValidations

        it 'patches the amount alone' do
          update

          expect(sent_operations).to eq([['replace', amount_path]])
        end
      end

      context 'when the cart has no delivery for its address' do
        before { Spree::DeliveryRate.where(fulfillment: cart.fulfillments).delete_all }

        it 'refuses when the cart has no delivery for its address' do
          expect { update }.to raise_error(Spree::Core::GatewayError, 'PayPal cannot be offered a delivery for this address')

          expect(orders_api).not_to have_received(:patch_order)
        end
      end

      context 'when the cart has no address yet' do
        let(:cart) { create(:cart_with_line_items, customer: customer) }

        it 'refuses, since nothing can be delivered' do
          expect { update }.to raise_error(Spree::Core::GatewayError, 'PayPal cannot be offered a delivery for this address')

          expect(orders_api).not_to have_received(:patch_order)
        end
      end

      %w[processing completed failed canceled].each do |status|
        context "when the session is #{status}" do
          before { payment_session.update!(status: status) }

          it 'refuses once the session is no longer pending' do
            expect { update }.to raise_error(Spree::Core::GatewayError, 'This PayPal payment session can no longer change')

            expect(orders_api).not_to have_received(:patch_order)
          end
        end
      end

      context 'when PayPal refuses the update' do
        before do
          allow(orders_api).to receive(:patch_order).and_raise(paypal_issue_error(422, 'PREFERRED_SHIPPING_OPTION_AMOUNT_MISMATCH'))
        end

        it 'raises a gateway error and leaves the session amount as it was' do
          expect { update }.to raise_error(Spree::Core::GatewayError, /PayPal API error/)

          expect(payment_session.reload.amount).to eq(earlier_amount)
        end
      end

      # The cart now holds only downloads, which PayPal was asked to ship.
      context 'when the cart is now download-only' do
        let(:cart) { create_digital_cart(customer: customer) }

        it 'refuses before PayPal is asked, and leaves the session pending' do
          expect { update }.to raise_error(Spree::Core::GatewayError, 'PayPal asked for a shipping address, and this cart no longer needs one')

          expect([patch_requests, payment_session.reload.status]).to eq([[], 'pending'])
        end
      end
    end

    # A cart of downloads: PayPal was asked for no address.
    context 'when the session is express with no shipping' do
      let(:cart) { create_digital_cart(customer: customer) }
      let(:store) { cart.store }
      let(:stored_data) { fixture('paypal_order').merge(storefront_keys, 'express' => true, 'shipping' => false) }
      let(:amount_path) { "/purchase_units/@reference_id=='default'/amount" }
      let(:patch_requests) { [] }

      before do
        payment_session.update!(amount: cart.total - 2)
        allow(orders_api).to receive(:patch_order) { |request| patch_requests << request }
      end

      it 'patches the amount alone, though the cart has no delivery' do
        update

        expect([patch_requests.sole['body'].map { |patch| [patch.op, patch.path] }, payment_session.reload.amount])
          .to eq([[['replace', amount_path]], cart.total_minus_store_credits])
      end

      # Another tab added an item that ships while PayPal's popup was open.
      context 'when an item that ships was added' do
        before { add_physical_line(cart) }

        it 'refuses before PayPal is asked, and leaves the session pending' do
          expect { update }.to raise_error(Spree::Core::GatewayError, 'PayPal was not asked for a shipping address, and this cart now needs one')

          expect([patch_requests, payment_session.reload.status]).to eq([[], 'pending'])
        end
      end
    end
  end

  describe '#complete_payment_session' do
    let(:payment_session) { create(:paypal_merchant_payment_session, cart: cart, payment_method: gateway) }
    let(:approved_order) { { 'id' => payment_session.external_id, 'status' => 'APPROVED' } }
    let(:captured) { captured_order('COMPLETED') }

    before do
      allow(orders_api).to receive_messages(get_order: paypal_response(approved_order), capture_order: paypal_response(captured))
    end

    def complete
      gateway.complete_payment_session(payment_session: payment_session)
    end

    it 'captures the approved PayPal order' do
      complete

      expect(orders_api).to have_received(:capture_order).with('id' => payment_session.external_id, 'prefer' => 'return=representation')
    end

    it 'returns the session' do
      expect(complete).to eq(payment_session)
    end

    it 'stores the captured PayPal order on the session' do
      complete

      expect(payment_session.reload.external_data).to eq(captured)
    end

    context 'when the capture is COMPLETED' do
      it 'completes the session' do
        complete

        expect(payment_session.reload).to be_completed
      end

      it 'creates one payment on the cart, keyed on the PayPal order id' do
        complete

        expect(payments_on_cart.pluck(:response_code)).to eq([payment_session.external_id])
      end

      it 'completes the payment' do
        complete

        expect(payments_on_cart.sole).to be_completed
      end

      it 'records the PayPal capture id on the payment' do
        complete

        expect(payments_on_cart.sole.metadata['paypal_capture_id']).to eq('6F473251BB811841E')
      end

      it 'does not place the cart' do
        complete

        expect(cart.reload).to have_attributes(completed_at: nil, order: nil)
      end

      it 'records a gateway customer profile for the buyer' do
        complete

        expect(gateway.gateway_customers.where(customer: customer).pluck(:profile_id)).to eq(['RX8ZD67CZ67RU'])
      end

      context 'when the cart belongs to a guest' do
        let(:cart) { create(:cart_with_line_items, store: store) }

        it 'completes the session without a gateway customer profile' do
          complete

          expect([payment_session.reload.status, gateway.gateway_customers.count]).to eq(['completed', 0])
        end
      end
    end

    context 'when the capture is PENDING' do
      let(:captured) { captured_order('PENDING') }

      it 'completes the session' do
        complete

        expect(payment_session.reload).to be_completed
      end

      it 'creates a payment that is not completed yet' do
        complete

        expect(payments_on_cart.sole).to have_attributes(completed?: false, pending?: true)
      end
    end

    # PayPal can report the order COMPLETED while the capture inside it failed.
    %w[DECLINED FAILED].each do |capture_status|
      context "when the order is COMPLETED but its capture is #{capture_status}" do
        let(:captured) { captured_order(capture_status) }

        it 'fails the session' do
          complete

          expect(payment_session.reload).to be_failed
        end

        it 'keeps the decline as a failed payment from Spree 6.1, naming the capture' do
          complete

          expect_declined_attempt(
            failure_kind: 'declined',
            reason: [{ 'message' => "PayPal did not take this payment (capture #{capture_status}).", 'code' => capture_status }]
          )
          expect(payments_on_cart.pluck(:response_code)).to eq(spree_records_declines? ? [payment_session.reload.paypal_capture_id] : [])
        end
      end
    end

    # A card capture names why the card processor refused it.
    {
      '5120' => 'insufficient_funds',
      '5400' => 'expired_card',
      '5110' => 'incorrect_cvc',
      '00N7' => 'incorrect_cvc',
      '1330' => 'incorrect_number',
      '9520' => 'lost_or_stolen',
      '9500' => 'risk_rule',
      'ZZZZ' => 'declined'
    }.each do |processor_code, failure_kind|
      context "when the card processor declined the capture with #{processor_code}" do
        let(:captured) { captured_order('DECLINED', processor_code: processor_code) }

        it "keeps the decline from Spree 6.1 as #{failure_kind}, with the processor's code" do
          complete

          expect_declined_attempt(
            failure_kind: failure_kind,
            reason: [{ 'message' => 'PayPal did not take this payment (capture DECLINED).', 'code' => processor_code }]
          )
        end
      end
    end

    it 'gives every failure kind as one Spree 6.1 knows', if: defined?(Spree::PaymentResponse::FAILURE_KINDS) do
      kinds = described_class::PAYPAL_FAILURE_KINDS.values + described_class::PAYPAL_PROCESSOR_FAILURE_KINDS.values

      expect(kinds.map(&:to_s) - Spree::PaymentResponse::FAILURE_KINDS.map(&:to_s)).to eq([])
    end

    context 'when the PayPal order has no capture' do
      let(:captured) { fixture('captured_paypal_order').tap { |data| data['purchase_units'][0].delete('payments') } }

      it 'fails the session' do
        complete

        expect(payment_session.reload).to be_failed
      end

      it 'creates no payment' do
        complete

        expect(payments_on_cart).to be_empty
      end
    end

    context 'when PayPal has already captured (Apple Pay confirmOrder)' do
      let(:approved_order) { captured }

      it 'does not capture again' do
        complete

        expect(orders_api).not_to have_received(:capture_order)
      end

      it 'completes the session' do
        complete

        expect(payment_session.reload).to be_completed
      end
    end

    context 'when the PayPal order amount no longer matches the amount due' do
      # e.g. a gift card applied, or the cart changed, after the PayPal order
      # was created. Capturing would take the stale amount.
      let(:approved_order) do
        {
          'id' => payment_session.external_id,
          'status' => 'APPROVED',
          'purchase_units' => [{ 'amount' => { 'currency_code' => 'USD', 'value' => (cart.total + 20).to_s } }]
        }
      end

      it 'does not capture, fails the session and raises' do
        expect { complete }.to raise_error(Spree::Core::GatewayError, /does not match the amount due/)

        expect(orders_api).not_to have_received(:capture_order)
        expect(payment_session.reload.status).to eq('failed')
      end

      # Nobody declined anything, and no money moved.
      it 'records no failed payment' do
        expect { complete }.to raise_error(Spree::Core::GatewayError)

        expect(payments_on_cart).to be_empty
      end
    end

    context 'when the PayPal order amount matches the amount due' do
      let(:approved_order) do
        {
          'id' => payment_session.external_id,
          'status' => 'APPROVED',
          'purchase_units' => [{ 'amount' => { 'currency_code' => 'USD', 'value' => format('%.2f', cart.total) } }]
        }
      end

      it 'captures' do
        complete

        expect(orders_api).to have_received(:capture_order)
      end
    end

    # The card form is filled in below the address, so a buyer can correct the
    # address after PayPal's order was made with the old one.
    context 'when a card order holds a delivery address' do
      let(:cart) { create(:cart_ready_for_delivery, customer: customer) }
      let(:store) { cart.store }
      let(:name_path) { "/purchase_units/@reference_id=='default'/shipping/name" }
      let(:address_path) { "/purchase_units/@reference_id=='default'/shipping/address" }
      let(:payment_source) { { 'card' => { 'last_digits' => '8881' } } }
      let(:patch_requests) { [] }
      # PayPal gives an address back as it was sent, without the empty fields.
      let(:address_at_paypal) { address_now.compact_blank }
      let(:name_at_paypal) { cart.ship_address.full_name }
      let(:approved_order) do
        {
          'id' => payment_session.external_id,
          'status' => 'APPROVED',
          'payment_source' => payment_source,
          'purchase_units' => [{
            'amount' => { 'currency_code' => 'USD', 'value' => format('%.2f', cart.total) },
            'shipping' => { 'name' => { 'full_name' => name_at_paypal }, 'address' => address_at_paypal }
          }]
        }
      end

      before { allow(orders_api).to receive(:patch_order) { |request| patch_requests << request } }

      def address_now
        address = cart.ship_address
        {
          'address_line_1' => address.address1, 'address_line_2' => address.address2.to_s,
          'admin_area_2' => address.city, 'admin_area_1' => address.state_code.to_s,
          'postal_code' => address.postal_code, 'country_code' => address.country_code
        }
      end

      def sent_operations
        patch_requests.sole['body'].map { |patch| [patch.op, patch.path, patch.value] }
      end

      it 'asks PayPal for no change when the address is the one it has' do
        complete

        expect(patch_requests).to be_empty
      end

      context 'when the street was corrected' do
        let(:address_at_paypal) { address_now.compact_blank.merge('address_line_1' => '1 Old Street') }

        it "gives PayPal's order the cart's address" do
          complete

          expect([patch_requests.sole['id'], sent_operations]).to eq([payment_session.external_id, [['add', address_path, address_now]]])
        end

        it 'changes the address before it captures' do
          complete

          expect(orders_api).to have_received(:patch_order).ordered
          expect(orders_api).to have_received(:capture_order).ordered
        end

        it 'completes the session' do
          complete

          expect(payment_session.reload).to be_completed
        end
      end

      # PayPal merges an address into the one it has: a field left out keeps
      # its old value.
      context 'when the second address line was removed' do
        let(:address_at_paypal) { address_now.merge('address_line_2' => 'Flat 2') }

        before { cart.ship_address.update!(address2: nil) }

        it 'sends the line empty, so PayPal clears it' do
          complete

          expect(sent_operations.sole.last).to include('address_line_2' => '')
        end
      end

      context 'when only the name was corrected' do
        let(:name_at_paypal) { 'Someone Else' }

        it 'changes the name alone' do
          complete

          expect(sent_operations).to eq([['add', name_path, { 'full_name' => cart.ship_address.full_name }]])
        end
      end

      # The order made for the earlier amount is never captured.
      context 'when the amount due changed too' do
        let(:address_at_paypal) { address_now.compact_blank.merge('address_line_1' => '1 Old Street') }

        before { approved_order['purchase_units'][0]['amount']['value'] = format('%.2f', cart.total + 20) }

        it 'refuses without changing the address' do
          expect { complete }.to raise_error(Spree::Core::GatewayError, /does not match the amount due/)

          expect(patch_requests).to be_empty
        end
      end

      # The address is a record: it never stops a payment.
      {
        'refuses the address' => -> { paypal_issue_error(422, 'INVALID_PARAMETER_VALUE') },
        'answers with a server error' => -> { paypal_api_error(503) },
        'sends an answer that cannot be read' => -> { unreadable_paypal_answer },
        'does not answer' => -> { Faraday::TimeoutError.new }
      }.each do |outcome, error|
        context "when PayPal #{outcome}" do
          let(:address_at_paypal) { address_now.compact_blank.merge('address_line_1' => '1 Old Street') }

          before do
            allow(orders_api).to receive(:patch_order).and_raise(instance_exec(&error))
            allow(Rails.logger).to receive(:warn)
          end

          it 'takes the payment' do
            complete

            expect([payment_session.reload.status, payments_on_cart.sole.completed?]).to eq(['completed', true])
          end

          it 'logs a warning without the address' do
            complete

            expect(Rails.logger).to have_received(:warn)
              .with(a_string_including(payment_session.external_id).and(satisfy { |line| line.exclude?(cart.ship_address.address1) }))
          end
        end
      end

      # The buyer approved that address in PayPal's own window.
      context 'when the buyer paid with a PayPal wallet' do
        let(:payment_source) { { 'paypal' => { 'email_address' => 'buyer@example.com' } } }
        let(:address_at_paypal) { address_now.compact_blank.merge('address_line_1' => '1 Old Street') }

        it 'leaves the address alone' do
          complete

          expect(patch_requests).to be_empty
        end
      end

      # PayPal's popup takes cards too, and the address is the one the buyer
      # gave PayPal, whatever paid for the order.
      context 'when the buyer paid by card in an express popup' do
        let(:address_at_paypal) { address_now.compact_blank.merge('address_line_1' => '1 Chosen Street') }

        before do
          payment_session.update!(external_data: payment_session.external_data.merge('express' => true))
          allow(Spree::PaypalMerchant::ApplyExpressDetails).to receive(:new)
            .and_return(instance_double(Spree::PaypalMerchant::ApplyExpressDetails, call: nil))
        end

        it 'leaves the address alone' do
          complete

          expect([patch_requests.size, payment_session.reload.status]).to eq([0, 'completed'])
        end
      end

      context "when PayPal's order has no delivery address" do
        before { approved_order['purchase_units'][0].delete('shipping') }

        it 'adds none' do
          complete

          expect(patch_requests).to be_empty
        end
      end
    end

    # The result of the bank's 3-D Secure check on a card.
    context 'when the bank was asked to confirm the card' do
      let(:authentication) { { 'liability_shift' => 'NO', 'three_d_secure' => { 'enrollment_status' => 'Y', 'authentication_status' => 'N' } } }
      let(:card_source) { { 'card' => { 'last_digits' => '5620', 'authentication_result' => authentication } } }
      let(:approved_order) { { 'id' => payment_session.external_id, 'status' => 'APPROVED', 'payment_source' => card_source } }

      it 'takes no money when the check failed' do
        complete

        expect(orders_api).not_to have_received(:capture_order)
      end

      it 'fails the session, and returns it as for any declined card' do
        expect(complete).to eq(payment_session)
        expect(payment_session.reload).to be_failed
      end

      it 'keeps the attempt with the reason from Spree 6.1' do
        complete

        expect_declined_attempt(failure_kind: 'authentication_failed', reason: [hash_including('code' => '3DS_N')])
      end

      context 'when the check passed' do
        let(:authentication) { { 'liability_shift' => 'POSSIBLE', 'three_d_secure' => { 'enrollment_status' => 'Y', 'authentication_status' => 'Y' } } }

        it 'captures and completes the session' do
          complete

          expect(orders_api).to have_received(:capture_order)
          expect(payment_session.reload).to be_completed
        end
      end

      # PayPal took the money already, so the payment has to be recorded.
      context 'when PayPal has already captured' do
        let(:approved_order) { captured.merge('payment_source' => card_source) }

        it 'completes the session' do
          complete

          expect(payment_session.reload).to be_completed
        end
      end

      # The storefront says which sessions are express, so being one can't be a
      # way past a failed check.
      context 'when the session is express' do
        let(:payment_session) do
          create(:paypal_merchant_payment_session, cart: cart, payment_method: gateway, external_data: { 'express' => true })
        end

        before { allow(Spree::PaypalMerchant::ApplyExpressDetails).to receive(:new).and_return(instance_double(Spree::PaypalMerchant::ApplyExpressDetails, call: true)) }

        it 'takes no money, and fails the session' do
          complete

          expect(orders_api).not_to have_received(:capture_order)
          expect(payment_session.reload).to be_failed
        end

        it "leaves the cart without PayPal's address and delivery" do
          complete

          expect(Spree::PaypalMerchant::ApplyExpressDetails).not_to have_received(:new)
        end
      end
    end

    context 'when PayPal refuses the capture' do
      before { allow(orders_api).to receive(:capture_order).and_raise(paypal_api_error(422)) }

      it 'marks the session as failed and raises GatewayError' do
        expect { complete }.to raise_error(Spree::Core::GatewayError, /PayPal API error/)

        expect(payment_session.reload.status).to eq('failed')
      end

      # PayPal named no issue: more likely the store's setup than the buyer's bank.
      it 'keeps the refusal as a provider error from Spree 6.1' do
        expect { complete }.to raise_error(Spree::Core::GatewayError)

        expect_declined_attempt(failure_kind: 'provider_error', reason: [{ 'message' => 'HTTP 422' }])
      end
    end

    context "when PayPal declines the buyer's funding source" do
      before { allow(orders_api).to receive(:capture_order).and_raise(paypal_issue_error(422, 'INSTRUMENT_DECLINED')) }

      it 'fails the session and raises a gateway error' do
        expect { complete }.to raise_error(Spree::Core::GatewayError)

        expect(payment_session.reload).to be_failed
      end

      it "keeps the decline as a failed payment from Spree 6.1, with PayPal's issue" do
        expect { complete }.to raise_error(Spree::Core::GatewayError)

        expect_declined_attempt(failure_kind: 'declined', reason: [hash_including('code' => 'INSTRUMENT_DECLINED')])
      end
    end

    context 'when PayPal refuses an expired card' do
      before { allow(orders_api).to receive(:capture_order).and_raise(paypal_issue_error(422, 'CARD_EXPIRED')) }

      it 'keeps the attempt as a failed payment from Spree 6.1, as an expired card' do
        expect { complete }.to raise_error(Spree::Core::GatewayError)

        expect_declined_attempt(failure_kind: 'expired_card', reason: [hash_including('code' => 'CARD_EXPIRED')])
      end
    end

    context 'when PayPal refuses with an issue the gem does not know' do
      before { allow(orders_api).to receive(:capture_order).and_raise(paypal_issue_error(422, 'SOMETHING_NEW')) }

      it 'keeps the attempt as a provider error from Spree 6.1, not a decline' do
        expect { complete }.to raise_error(Spree::Core::GatewayError)

        expect_declined_attempt(failure_kind: 'provider_error', reason: [hash_including('code' => 'SOMETHING_NEW')])
      end
    end

    context 'when PayPal wants the buyer to act before it captures' do
      before { allow(orders_api).to receive(:capture_order).and_raise(paypal_issue_error(422, 'PAYER_ACTION_REQUIRED')) }

      it 'keeps the attempt as a failed payment from Spree 6.1, as action required' do
        expect { complete }.to raise_error(Spree::Core::GatewayError)

        expect_declined_attempt(failure_kind: 'action_required', reason: [hash_including('code' => 'PAYER_ACTION_REQUIRED')])
      end
    end

    # The SDK's error has a nil message when PayPal's body carries none.
    context 'when PayPal refuses the capture with issue descriptions only' do
      before { allow(orders_api).to receive(:capture_order).and_raise(paypal_error_without_message(422, 'The instrument presented was declined')) }

      it "raises a gateway error with PayPal's description" do
        expect { complete }.to raise_error(Spree::Core::GatewayError, 'PayPal API error: The instrument presented was declined')
      end
    end

    # PayPal can send these after it has captured, so the outcome is unknown:
    # the session must stay usable for a retry that reads the order again.
    [401, 408, 429, 500, 503].each do |status_code|
      context "when the capture is answered with #{status_code}" do
        before { allow(orders_api).to receive(:capture_order).and_raise(paypal_api_error(status_code)) }

        it 'raises a gateway error and leaves the session pending, with no failed payment' do
          expect { complete }.to raise_error(Spree::Core::GatewayError)

          expect([payment_session.reload.status, payments_on_cart.count]).to eq(['pending', 0])
        end
      end
    end

    # The storefront keeps reading these from the session while it is still open.
    context 'when the session carries the storefront keys' do
      let(:storefront_keys) { { 'client_token' => 'test-client-token', 'enable_apple_pay' => true, 'enable_card_fields' => true } }
      let(:payment_session) do
        create(:paypal_merchant_payment_session, cart: cart, payment_method: gateway, external_data: fixture('paypal_order').merge(storefront_keys))
      end

      context 'when the capture is answered with a server error' do
        before { allow(orders_api).to receive(:capture_order).and_raise(paypal_api_error(503)) }

        it 'leaves the session pending with the storefront keys' do
          expect { complete }.to raise_error(Spree::Core::GatewayError)

          expect(payment_session.reload).to be_pending.and have_attributes(external_data: a_hash_including(storefront_keys))
        end
      end

      context 'when the capture is COMPLETED' do
        it 'stores the captured order over the stored one and keeps the storefront keys' do
          complete

          expect(payment_session.reload.external_data).to eq(captured.merge(storefront_keys))
        end
      end

      context 'when the capture is PENDING' do
        let(:captured) { captured_order('PENDING') }

        it 'stores the captured order and keeps the storefront keys' do
          complete

          expect(payment_session.reload).to have_attributes(paypal_capture_status: 'PENDING', external_data: a_hash_including(storefront_keys))
        end
      end
    end

    [429, 503].each do |status_code|
      context "when a #{status_code} hid a capture that went through" do
        before { allow(orders_api).to receive(:capture_order).and_raise(paypal_api_error(status_code)) }

        # The first confirm gets the error; PayPal had captured, and the buyer confirms again.
        def confirm_twice
          expect { complete }.to raise_error(Spree::Core::GatewayError)
          allow(orders_api).to receive(:get_order).and_return(paypal_response(captured))

          gateway.complete_payment_session(payment_session: payment_session.reload)
        end

        it 'settles one completed payment on the retry' do
          confirm_twice

          expect(payments_on_cart.map { |payment| [payment.response_code, payment.completed?] }).to eq([[payment_session.external_id, true]])
        end

        it 'completes the session on the retry' do
          confirm_twice

          expect(payment_session.reload).to be_completed
        end

        it 'does not capture again on the retry' do
          confirm_twice

          expect(orders_api).to have_received(:capture_order).once
        end
      end
    end

    [Faraday::TimeoutError, Faraday::ConnectionFailed, Faraday::SSLError, Net::HTTP::Persistent::Error].each do |transport_error|
      context "when the capture gets no answer (#{transport_error})" do
        before { allow(orders_api).to receive(:capture_order).and_raise(transport_error) }

        it 'raises a gateway error and leaves the session pending' do
          expect { complete }.to raise_error(Spree::Core::GatewayError, /connection error/)

          expect(payment_session.reload).to be_pending
        end
      end
    end

    # A 502 or 503 with an HTML body: the SDK cannot build its error, so it
    # raises TypeError instead of an APIException. PayPal may have captured.
    context 'when PayPal answers the capture with a server error that is not JSON' do
      before { allow(orders_api).to receive(:capture_order).and_raise(unreadable_paypal_answer) }

      it 'raises a gateway error and leaves the session pending' do
        expect { complete }.to raise_error(Spree::Core::GatewayError, /could not be read/)

        expect(payment_session.reload).to be_pending
      end

      it 'settles the capture on a retry once PayPal answers' do
        expect { complete }.to raise_error(Spree::Core::GatewayError)
        allow(orders_api).to receive(:get_order).and_return(paypal_response(captured))

        gateway.complete_payment_session(payment_session: payment_session.reload)

        expect([payment_session.reload.status, payments_on_cart.sole.completed?]).to eq(['completed', true])
      end
    end

    # Through core's workflow, as the storefront's confirm call runs it.
    context 'when the confirm workflow meets a server error that is not JSON' do
      before { allow(orders_api).to receive(:capture_order).and_raise(unreadable_paypal_answer) }

      it 'fails the workflow rather than raising' do
        expect(Spree::PaymentSessions::Complete.call(payment_session: payment_session)).to be_failure
      end
    end

    # A double-submitted confirm: the other request captured first.
    context 'when PayPal reports the order already captured' do
      before do
        allow(orders_api).to receive(:get_order).and_return(paypal_response(approved_order), paypal_response(captured))
        allow(orders_api).to receive(:capture_order).and_raise(paypal_issue_error(422, 'ORDER_ALREADY_CAPTURED'))
      end

      it 'reads the order again' do
        complete

        expect(orders_api).to have_received(:get_order).twice
      end

      it 'completes the session' do
        complete

        expect(payment_session.reload).to be_completed
      end

      it 'settles one completed payment' do
        complete

        expect(payments_on_cart.sole).to be_completed
      end

      context 'when the other request has already settled the payment' do
        before do
          winner = Spree::PaymentSession.find(payment_session.id)
          winner.update!(external_data: captured)
          winner.process
          winner.settle_payment!(captured: true)
        end

        it 'keeps one payment and completes the session' do
          complete

          expect([payments_on_cart.count, payment_session.reload.status]).to eq([1, 'completed'])
        end
      end
    end

    # A stale browser tab must never capture for a session that can no longer be used.
    %w[canceled failed].each do |status|
      context "when the session is #{status}" do
        before { payment_session.update!(status: status) }

        it 'raises a gateway error without capturing' do
          expect { complete }.to raise_error(Spree::Core::GatewayError)

          expect(orders_api).not_to have_received(:capture_order)
        end
      end
    end

    context 'when the session belongs to a placed order' do
      let(:placed_order) { create(:order, store: store) }
      let(:payment_session) do
        create(:paypal_merchant_payment_session, cart: nil, order: placed_order, payment_method: gateway, amount: 10)
      end

      it 'raises a gateway error without capturing' do
        expect { complete }.to raise_error(Spree::Core::GatewayError)

        expect(orders_api).not_to have_received(:capture_order)
      end
    end

    # The buyer gave the address and chose the delivery in PayPal's popup, so
    # the cart has only the partial address PayPal revealed before approval.
    context 'when the session is express' do
      # Delivery at 10.00 (Spree's default, selected) or 15.00, on the cart's
      # one fulfillment. The items are priced as Spree prices them for an
      # address, so PayPal's address changes the total only by the delivery.
      let(:cart) do
        create(:cart_ready_for_delivery, customer: customer).tap do |cart|
          create(:delivery_method, store: cart.store).calculator.tap do |calculator|
            calculator.preferred_amount = 15
            calculator.preferred_currency = cart.currency
            calculator.save!
          end
          cart.recalculate_for_address_change!(keep_selection: true)
        end
      end
      let(:store) { cart.store }
      let(:payment_session) do
        create(:paypal_merchant_payment_session, cart: cart, payment_method: gateway, external_data: fixture('paypal_order').merge('express' => true))
      end
      # What the cart owes with the 15.00 delivery the buyer chose in PayPal.
      let(:due) { cart.total - 10 + 15 }
      let(:approved_order) do
        fixture('approved_express_paypal_order').tap do |data|
          data['id'] = payment_session.external_id
          data['purchase_units'][0]['amount']['value'] = format('%.2f', due)
          standard, express = data['purchase_units'][0]['shipping']['options']
          standard['id'] = delivery_method_costing(10).prefixed_id
          express['id'] = delivery_method_costing(15).prefixed_id
        end
      end
      let(:captured) do
        captured_order('COMPLETED').tap do |data|
          data['purchase_units'][0]['amount']['value'] = format('%.2f', due)
          data['purchase_units'][0]['payments']['captures'][0]['amount']['value'] = format('%.2f', due)
        end
      end

      def delivery_method_costing(amount)
        cart.fulfillments.sole.delivery_rates.find_by(cost: amount).delivery_method
      end

      it "captures an express order after writing PayPal's details" do
        complete

        expect(orders_api).to have_received(:capture_order).with('id' => payment_session.external_id, 'prefer' => 'return=representation')
      end

      it "settles the payment on the cart with PayPal's address" do
        complete

        expect([payment_session.reload.status, payments_on_cart.sole.amount, cart.reload.ship_address.address1]).to eq(['completed', due, '1 Example Way'])
      end

      # Another tab added an item after the buyer approved in PayPal.
      it 'fails without capturing when the cart total moved after approval' do
        create(:line_item, cart: cart, order: nil, price: 7)
        cart.line_items.reload
        cart.recalculate_totals!

        expect { complete }.to raise_error(Spree::Core::GatewayError, /does not match the amount due/)

        expect(orders_api).not_to have_received(:capture_order)
        expect(payment_session.reload.status).to eq('failed')
      end

      it 'fails without capturing when the delivery chosen in PayPal is no longer offered' do
        approved_order['purchase_units'][0]['shipping']['options'][1]['id'] = 'dm_withdrawn'

        expect { complete }.to raise_error(Spree::Core::GatewayError, 'The delivery chosen in PayPal is not available for this address')

        expect(orders_api).not_to have_received(:capture_order)
        expect(payment_session.reload.status).to eq('failed')
      end

      # PayPal declined nothing, and no money moved.
      it 'records no failed payment when the details cannot be written' do
        approved_order['purchase_units'][0]['shipping']['options'][1]['id'] = 'dm_withdrawn'

        expect { complete }.to raise_error(Spree::Core::GatewayError)

        expect(payments_on_cart).to be_empty
      end

      context 'when a 503 hid a capture that went through' do
        before { allow(orders_api).to receive(:capture_order).and_raise(paypal_api_error(503)) }

        # The first confirm wrote the details and got the error; PayPal had
        # captured, and the buyer confirms again.
        def confirm_twice
          expect { complete }.to raise_error(Spree::Core::GatewayError)
          allow(orders_api).to receive(:get_order).and_return(paypal_response(captured))
          allow(Spree::PaypalMerchant::ApplyExpressDetails).to receive(:new).and_call_original

          gateway.complete_payment_session(payment_session: payment_session.reload)
        end

        it 'does not rewrite details on a retry after the capture' do
          confirm_twice

          expect(Spree::PaypalMerchant::ApplyExpressDetails).not_to have_received(:new)
        end

        it 'settles the capture on the retry' do
          confirm_twice

          expect([payment_session.reload.status, payments_on_cart.sole.amount]).to eq(['completed', due])
        end
      end
    end
  end

  describe '#complete_payment_session on a download-only cart' do
    # A guest's cart: no email until checkout.
    let(:cart) { create_digital_cart(store: store, customer: nil, email: nil) }
    let(:payment_session) do
      create(:paypal_merchant_payment_session, cart: cart, payment_method: gateway,
                                               external_data: fixture('paypal_order').merge('express' => true, 'shipping' => false))
    end
    let(:approved_order) do
      fixture('approved_express_digital_paypal_order').tap do |data|
        data['id'] = payment_session.external_id
        data['purchase_units'][0]['amount']['value'] = format('%.2f', cart.total)
      end
    end
    let(:captured) { captured_order('COMPLETED') }

    before do
      allow(orders_api).to receive_messages(get_order: paypal_response(approved_order), capture_order: paypal_response(captured))
    end

    def complete
      gateway.complete_payment_session(payment_session: payment_session)
    end

    it "writes the payer's email and settles the capture" do
      complete

      expect([cart.reload.email, payment_session.reload.status, payments_on_cart.sole.amount])
        .to eq(['ada.lovelace@example.com', 'completed', cart.total])
    end

    it 'writes no address and selects no delivery' do
      complete

      cart.reload
      expect([cart.ship_address, cart.bill_address, cart.fulfillments.filter_map(&:selected_delivery_rate_id)]).to eq([nil, nil, []])
    end

    it "keeps the cart's own email" do
      cart.update!(email: 'buyer@example.com')

      complete

      expect(cart.reload.email).to eq('buyer@example.com')
    end

    it "writes a signed-in customer's own email, and leaves their saved address off the cart" do
      customer.update!(bill_address: create(:address, customer: customer))
      cart.update!(customer: customer)

      complete

      cart.reload
      expect([cart.email, cart.bill_address_id, payment_session.reload.status]).to eq([customer.email, nil, 'completed'])
    end

    # The buyer confirms again once PayPal has captured.
    it 'writes and captures once when completed twice' do
      complete
      allow(orders_api).to receive(:get_order).and_return(paypal_response(captured))
      allow(Spree::PaypalMerchant::ApplyExpressDetails).to receive(:new).and_call_original

      gateway.complete_payment_session(payment_session: payment_session.reload)

      expect(Spree::PaypalMerchant::ApplyExpressDetails).not_to have_received(:new)
      expect(orders_api).to have_received(:capture_order).once
      expect(payments_on_cart.count).to eq(1)
    end

    # Another tab added an item that ships while PayPal's popup was open.
    context 'when an item that ships was added' do
      before { add_physical_line(cart) }

      it 'fails the session without capturing' do
        expect { complete }.to raise_error(Spree::Core::GatewayError, 'PayPal was not asked for a shipping address, and this cart now needs one')

        expect(orders_api).not_to have_received(:capture_order)
        expect(payment_session.reload.status).to eq('failed')
      end

      # PayPal declined nothing, and no money moved.
      it 'records no payment' do
        expect { complete }.to raise_error(Spree::Core::GatewayError)

        expect(payments_on_cart).to be_empty
      end
    end

    # A session created before the cart lost its last item that ships.
    context 'when the session asked PayPal for a shipping address' do
      let(:payment_session) do
        create(:paypal_merchant_payment_session, cart: cart, payment_method: gateway, external_data: fixture('paypal_order').merge('express' => true))
      end
      let(:approved_order) { fixture('approved_express_paypal_order').merge('id' => payment_session.external_id) }

      it 'fails the session without capturing, and records no payment' do
        expect { complete }.to raise_error(Spree::Core::GatewayError, 'PayPal asked for a shipping address, and this cart no longer needs one')

        expect(orders_api).not_to have_received(:capture_order)
        expect([payment_session.reload.status, payments_on_cart.count]).to eq(['failed', 0])
      end
    end
  end

  describe '#cancel_payment_session' do
    let(:payment_session) { create(:paypal_merchant_payment_session, cart: cart, payment_method: gateway) }

    def cancel
      gateway.cancel_payment_session(payment_session: payment_session)
    end

    context 'when the PayPal order has not been captured' do
      before { allow(orders_api).to receive(:get_order).and_return(paypal_response(fixture('paypal_order'))) }

      it 'returns true' do
        expect(cancel).to be true
      end

      it 'cancels the session' do
        cancel

        expect(payment_session.reload).to be_canceled
      end

      it 'reads the PayPal order for the session' do
        cancel

        expect(orders_api).to have_received(:get_order).with('id' => payment_session.external_id, 'prefer' => 'return=representation')
      end
    end

    # Money has moved, or is on its way: canceling would hide it.
    %w[COMPLETED PENDING PARTIALLY_REFUNDED].each do |capture_status|
      context "when the capture is #{capture_status}" do
        before { allow(orders_api).to receive(:get_order).and_return(paypal_response(captured_order(capture_status))) }

        it 'raises a gateway error and leaves the session unchanged' do
          expect { cancel }.to raise_error(Spree::Core::GatewayError)

          expect(payment_session.reload).to be_pending
        end
      end
    end

    context 'when the capture was declined' do
      before { allow(orders_api).to receive(:get_order).and_return(paypal_response(captured_order('DECLINED'))) }

      it 'cancels the session' do
        expect(cancel).to be true
      end
    end

    # An order PayPal does not know for these credentials can never be paid.
    context 'when PayPal does not know the order' do
      before { allow(orders_api).to receive(:get_order).and_raise(paypal_api_error(404)) }

      it 'cancels the session' do
        cancel

        expect(payment_session.reload).to be_canceled
      end
    end

    # Not a refusal: the caller has to be able to ask again.
    [Faraday::TimeoutError, Faraday::ConnectionFailed].each do |transport_error|
      context "when PayPal cannot be reached (#{transport_error})" do
        before { allow(orders_api).to receive(:get_order).and_raise(transport_error) }

        it 'raises the error as itself and leaves the session unchanged' do
          expect { cancel }.to raise_error(transport_error)

          expect(payment_session.reload).to be_pending
        end
      end
    end

    context 'when PayPal returns a server error' do
      before { allow(orders_api).to receive(:get_order).and_raise(paypal_api_error(503)) }

      it 'raises the API error as itself' do
        expect { cancel }.to raise_error(PaypalServerSdk::APIException)
      end
    end
  end

  describe '#parse_webhook_event' do
    let(:payment_session) { create(:paypal_merchant_payment_session, cart: cart, payment_method: gateway, external_id: 'ORDER-123') }
    let(:event_type) { 'PAYMENT.CAPTURE.COMPLETED' }
    let(:paypal_order_id) { 'ORDER-123' }
    let(:capture_id) { 'CAPTURE-456' }
    # A capture event names the capture in `id` and the PayPal order in `related_ids`.
    let(:raw_body) do
      { id: 'WH-EVENT-1', event_type: event_type,
        resource: { 'id' => capture_id, 'supplementary_data' => { 'related_ids' => { 'order_id' => paypal_order_id } } } }.to_json
    end
    let(:signed_headers) do
      {
        'PAYPAL-TRANSMISSION-ID' => 'tx-1',
        'PAYPAL-TRANSMISSION-TIME' => '2026-08-17T00:00:00Z',
        'PAYPAL-CERT-URL' => 'https://api.paypal.com/cert',
        'PAYPAL-AUTH-ALGO' => 'SHA256withRSA',
        'PAYPAL-TRANSMISSION-SIG' => 'sig'
      }
    end

    before { payment_session }

    context 'when webhook_secret is blank outside a local env' do
      before do
        gateway.update!(preferences: gateway.preferences.merge(webhook_secret: nil))
        allow(Rails.env).to receive(:local?).and_return(false)
      end

      it 'raises WebhookSignatureError' do
        expect do
          gateway.parse_webhook_event(raw_body, {})
        end.to raise_error(Spree::PaymentMethod::WebhookSignatureError, /webhook_secret is not configured/)
      end
    end

    context 'when webhook_secret is configured' do
      before { gateway.update!(preferences: gateway.preferences.merge(webhook_secret: 'WH-123')) }

      it 'raises when transmission headers are missing' do
        expect do
          gateway.parse_webhook_event(raw_body, {})
        end.to raise_error(Spree::PaymentMethod::WebhookSignatureError, /Missing PayPal webhook headers/)
      end

      context 'when the event is a refund' do
        include ActiveJob::TestHelper

        let(:event_type) { 'PAYMENT.CAPTURE.REFUNDED' }

        before do
          create(:payment, order: create(:completed_order_with_totals, store: store), payment_method: gateway, source: nil, skip_source_requirement: true,
                           status: 'completed', response_code: paypal_order_id, metadata: { 'paypal_capture_id' => capture_id })
        end

        it 'checks the signature before syncing anything' do
          expect do
            gateway.parse_webhook_event(raw_body, {})
          rescue Spree::PaymentMethod::WebhookSignatureError
            nil
          end.not_to have_enqueued_job
        end
      end

      it 'raises when PayPal reports an invalid signature' do
        stub_paypal_http(
          { 'access_token' => 'tok' },
          { 'verification_status' => 'FAILURE' }
        )

        expect do
          gateway.parse_webhook_event(raw_body, signed_headers)
        end.to raise_error(Spree::PaymentMethod::WebhookSignatureError, /Invalid webhook signature/)
      end

      # A transient failure is answered 401, so PayPal sends the event again.
      [Errno::ECONNRESET, OpenSSL::SSL::SSLError, Net::ProtocolError, EOFError].each do |transport_error|
        it "raises WebhookSignatureError when the check fails with #{transport_error}" do
          stub_paypal_http({ 'access_token' => 'tok' })
          allow(Net::HTTP.new('api-m.sandbox.paypal.com', 443)).to receive(:request).and_raise(transport_error)

          expect do
            gateway.parse_webhook_event(raw_body, signed_headers)
          end.to raise_error(Spree::PaymentMethod::WebhookSignatureError, /Webhook verification failed/)
        end
      end

      it 'returns captured when PayPal verifies the signature' do
        stub_paypal_http(
          { 'access_token' => 'tok' },
          { 'verification_status' => 'SUCCESS' }
        )

        result = gateway.parse_webhook_event(raw_body, signed_headers)
        expect(result[:action]).to eq(:captured)
      end
    end

    context 'when webhook_secret is blank in a local env' do
      before { gateway.update!(preferences: gateway.preferences.merge(webhook_secret: nil)) }

      # Whatever lands in metadata is merged into a payment's own, so it names the event, not the payload.
      it 'passes on only the event id and type as metadata' do
        result = gateway.parse_webhook_event(raw_body, {})
        expect(result[:metadata]).to eq(paypal_event_id: 'WH-EVENT-1', paypal_event_type: 'PAYMENT.CAPTURE.COMPLETED')
      end

      # The approved order has not been captured, so there is nothing to settle:
      # settling it would complete the session with no payment.
      context 'when the event is CHECKOUT.ORDER.APPROVED' do
        let(:raw_body) { { event_type: 'CHECKOUT.ORDER.APPROVED', resource: { 'id' => 'ORDER-123' } }.to_json }

        it 'returns nil' do
          expect(gateway.parse_webhook_event(raw_body, {})).to be_nil
        end
      end

      {
        'PAYMENT.CAPTURE.COMPLETED' => :captured,
        # A pending capture settles as a payment that is not completed yet.
        'PAYMENT.CAPTURE.PENDING' => :authorized,
        'PAYMENT.CAPTURE.DENIED' => :failed,
        'PAYMENT.CAPTURE.DECLINED' => :failed,
        'PAYMENT.CAPTURE.REVERSED' => :canceled
      }.each do |type, action|
        context "when the event is #{type}" do
          let(:event_type) { type }

          it "returns the #{action} action with the payment session" do
            expect(gateway.parse_webhook_event(raw_body, {})).to include(action: action, payment_session: payment_session)
          end
        end
      end

      context 'when the event is one the gem does not act on' do
        let(:event_type) { 'PAYMENT.CAPTURE.SOMETHING_NEW' }

        it 'returns nil' do
          expect(gateway.parse_webhook_event(raw_body, {})).to be_nil
        end
      end

      context 'when the PayPal order is unknown' do
        let(:paypal_order_id) { 'UNKNOWN' }

        it 'returns nil' do
          expect(gateway.parse_webhook_event(raw_body, {})).to be_nil
        end
      end

      context 'when the session belongs to another payment method' do
        let(:other_gateway) { create(:paypal_merchant_gateway, store: store) }
        let(:payment_session) { create(:paypal_merchant_payment_session, cart: cart, payment_method: other_gateway, external_id: 'ORDER-123') }

        it 'returns nil' do
          expect(gateway.parse_webhook_event(raw_body, {})).to be_nil
        end
      end

      context 'when the event has no PayPal order id' do
        let(:raw_body) { { event_type: 'PAYMENT.CAPTURE.COMPLETED', resource: { 'id' => 'CAPTURE-456' } }.to_json }

        it 'returns nil' do
          expect(gateway.parse_webhook_event(raw_body, {})).to be_nil
        end
      end

      # Payments taken on 5.x are keyed on the capture id, which Spree 6 cannot
      # link back to the session: a late or redelivered event would settle twice.
      context 'when the session was completed with a payment keyed on the capture id' do
        let(:payment_session) do
          create(:paypal_merchant_payment_session, cart: cart, payment_method: gateway, external_id: 'ORDER-123', status: 'completed')
        end

        before do
          cart.payments.create!(payment_method: gateway, response_code: payment_response_code, amount: payment_session.amount,
                                skip_source_requirement: true)
        end

        context 'when the payment holds the event capture id' do
          let(:payment_response_code) { 'CAPTURE-456' }

          it 'returns nil' do
            expect(gateway.parse_webhook_event(raw_body, {})).to be_nil
          end

          it 'returns nil for every capture event' do
            bodies = %w[PAYMENT.CAPTURE.PENDING PAYMENT.CAPTURE.DENIED PAYMENT.CAPTURE.REVERSED].map do |type|
              { event_type: type, resource: { 'id' => 'CAPTURE-456', 'supplementary_data' => { 'related_ids' => { 'order_id' => 'ORDER-123' } } } }.to_json
            end

            expect(bodies.map { |body| gateway.parse_webhook_event(body, {}) }).to all(be_nil)
          end
        end

        context 'when the payment is keyed on the PayPal order id, as Spree 6 does' do
          let(:payment_response_code) { 'ORDER-123' }

          it 'still returns the action: core ignores a payment it already settled' do
            expect(gateway.parse_webhook_event(raw_body, {})).to include(action: :captured)
          end
        end

        context 'when the payment holds another capture id' do
          let(:payment_response_code) { 'CAPTURE-OTHER' }

          it 'still returns the action' do
            expect(gateway.parse_webhook_event(raw_body, {})).to include(action: :captured)
          end
        end
      end

      context 'when the session is still pending and a payment holds the capture id' do
        before do
          cart.payments.create!(payment_method: gateway, response_code: 'CAPTURE-456', amount: payment_session.amount,
                                skip_source_requirement: true)
        end

        it 'still returns the action' do
          expect(gateway.parse_webhook_event(raw_body, {})).to include(action: :captured)
        end
      end

      # A refund of a completed payment has no payment-session action. The
      # gem syncs the payment's refunds from PayPal itself, and Spree, given
      # nil, enqueues nothing and answers PayPal 200.
      describe 'PAYMENT.CAPTURE.REFUNDED' do
        include ActiveJob::TestHelper
        include ActiveSupport::Testing::TimeHelpers

        # The event's resource is the refund, which links up to its capture.
        def refund_event(capture_id: 'CAPTURE-456', order_id: nil)
          links = [{ 'href' => 'https://api.paypal.com/v2/payments/refunds/REFUND-789', 'rel' => 'self', 'method' => 'GET' }]
          links << { 'href' => "https://api.paypal.com/v2/payments/captures/#{capture_id}", 'rel' => 'up', 'method' => 'GET' } if capture_id
          resource = { 'id' => 'REFUND-789', 'status' => 'COMPLETED', 'amount' => { 'currency_code' => 'USD', 'value' => '10.00' }, 'links' => links }
          resource['supplementary_data'] = { 'related_ids' => { 'order_id' => order_id } } if order_id

          { id: 'WH-REFUND-1', event_type: 'PAYMENT.CAPTURE.REFUNDED', resource_type: 'refund', resource: resource }.to_json
        end

        def parse(body = refund_event)
          gateway.parse_webhook_event(body, {})
        end

        let(:order) { create(:completed_order_with_totals, store: store) }
        let(:payment_method) { gateway }
        # Settled on Spree 6: the PayPal order id as response code, the capture id on the metadata.
        let!(:payment) do
          create(:payment, order: order, payment_method: payment_method, amount: order.total, status: 'completed', source: nil,
                           skip_source_requirement: true, response_code: 'ORDER-123', metadata: { 'paypal_capture_id' => 'CAPTURE-456' })
        end

        # No response code names the capture, so the payment is found by its metadata.
        it 'syncs the refunds of the payment whose metadata holds the capture, after the wait Spree gives payment webhooks' do
          freeze_time do
            expect { parse }.to have_enqueued_job(Spree::PaypalMerchant::SyncRefundsJob)
              .with(payment_id: payment.id).on_queue(Spree.queues.payment_webhooks.to_s).at(30.seconds.from_now)
          end
        end

        it 'returns nil, so Spree enqueues no payment-session action' do
          expect(parse).to be_nil
        end

        # Every PayPal host answers, so a lookup that asked PayPal (to read the
        # capture's order, say) would succeed here and be caught below.
        it 'finds the payment from the event alone, without asking PayPal' do
          stub_request(:any, /paypal\.com/).to_return(status: 200, body: '{}', headers: { 'Content-Type' => 'application/json' })

          parse

          expect(a_request(:any, /paypal\.com/)).not_to have_been_made
        end

        context 'when no payment holds the capture' do
          it 'syncs nothing, and returns nil' do
            result = nil

            expect { result = parse(refund_event(capture_id: 'CAPTURE-UNKNOWN')) }.not_to have_enqueued_job
            expect(result).to be_nil
          end
        end

        context 'when the payment holding the capture belongs to another payment method' do
          let(:payment_method) { create(:paypal_merchant_gateway, store: store) }

          it 'syncs nothing' do
            expect { parse }.not_to have_enqueued_job
          end
        end

        context 'when the refund names neither capture nor order' do
          it 'syncs nothing' do
            expect { parse(refund_event(capture_id: nil)) }.not_to have_enqueued_job
          end
        end

        context 'when the payment was taken on 5.x, keyed on the capture id' do
          let!(:payment) do
            create(:payment, order: order, payment_method: gateway, amount: order.total, status: 'completed', source: nil,
                             skip_source_requirement: true, response_code: 'CAPTURE-456')
          end

          it 'syncs its refunds' do
            expect { parse }.to have_enqueued_job(Spree::PaypalMerchant::SyncRefundsJob).with(payment_id: payment.id)
          end

          # The metadata expression has no index, and would read every payment
          # of the method.
          it 'finds it by response code, without searching payment metadata' do
            queries = []
            record_query = ->(*, payload) { queries << payload[:sql] }

            ActiveSupport::Notifications.subscribed(record_query, 'sql.active_record') { parse }

            expect([queries.grep(/response_code/).size, queries.grep(/paypal_capture_id/)]).to match([be_positive, []])
          end
        end

        context 'when the refund names its PayPal order' do
          it 'syncs the refunds of the payment for that order' do
            expect { parse(refund_event(capture_id: nil, order_id: 'ORDER-123')) }
              .to have_enqueued_job(Spree::PaypalMerchant::SyncRefundsJob).with(payment_id: payment.id)
          end
        end
      end
    end
  end

  def stub_paypal_http(*bodies)
    http = instance_double(Net::HTTP)
    allow(http).to receive(:use_ssl=)
    allow(http).to receive(:open_timeout=)
    allow(http).to receive(:read_timeout=)
    responses = bodies.map { |body| instance_double(Net::HTTPSuccess, body: body.to_json, code: '200') }
    allow(http).to receive(:request).and_return(*responses)
    allow(Net::HTTP).to receive(:new).and_return(http)
  end
end
