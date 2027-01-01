# frozen_string_literal: true

require 'net/http'
require 'openssl'

module Spree
  module PaypalMerchant
    class Gateway < ::Spree::Gateway
      ##
      # Payment-session lifecycle used by Spree 6 storefronts. Sessions belong
      # to a cart during checkout, and settle through Spree's shared
      # settlement path ({Spree::PaymentSession#settle_payment!}).
      #
      module PaymentSessions
        extend ActiveSupport::Concern

        ##
        # Client-error statuses PayPal can send whether or not it acted on the
        # request: rejected credentials, a request timeout, a rate limit.
        #
        AMBIGUOUS_CLIENT_ERROR_STATUSES = [401, 408, 429].freeze

        ##
        # What the gem's own calls to PayPal (the webhook signature check and
        # the Card Fields token) raise when PayPal could not be asked or did
        # not answer properly: a timeout, a refused or reset connection, a
        # failed TLS handshake, a broken HTTP exchange, a body that is not
        # JSON. A signature check that fails this way is answered 401, so
        # PayPal sends the event again.
        #
        OWN_REQUEST_ERRORS = [
          Timeout::Error, IOError, SystemCallError, OpenSSL::SSL::SSLError, Net::ProtocolError, SocketError, JSON::ParserError
        ].freeze

        ##
        # The webhook events the gem settles, and the action Spree 6 takes for
        # each. Anything else, such as CHECKOUT.ORDER.APPROVED, is ignored: an
        # approved order holds no capture, so settling it would complete the
        # session with no payment.
        #
        # A pending capture settles as a payment that is not completed yet; the
        # COMPLETED event then completes that same payment.
        #
        # A refund is not among them ({REFUND_EVENT}): it never cancels a
        # session.
        #
        WEBHOOK_ACTIONS = {
          'PAYMENT.CAPTURE.COMPLETED' => :captured,
          'PAYMENT.CAPTURE.PENDING' => :authorized,
          'PAYMENT.CAPTURE.DENIED' => :failed,
          'PAYMENT.CAPTURE.DECLINED' => :failed,
          'PAYMENT.CAPTURE.REVERSED' => :canceled
        }.freeze

        ##
        # The event PayPal sends for a refund of a capture, however it was
        # made. Its resource is the refund, which links up to its capture.
        # The gem records the refund itself ({SyncRefundsJob}).
        #
        REFUND_EVENT = 'PAYMENT.CAPTURE.REFUNDED'

        ##
        # Why a session's amount is refused: it is not what is due.
        #
        AMOUNT_CHANGE_MESSAGE = 'The amount of a PayPal payment session cannot change; create a new payment session for the new amount'

        ##
        # Why an express session is refused: its cart now needs shipping, and
        # PayPal was asked for no address ({Spree::PaymentSessions::PaypalMerchant#no_shipping?}).
        #
        EXPRESS_NOW_SHIPS_MESSAGE = 'PayPal was not asked for a shipping address, and this cart now needs one'

        ##
        # Why an express session is refused: its cart holds only downloads
        # now, and PayPal was asked for a shipping address.
        #
        EXPRESS_NO_LONGER_SHIPS_MESSAGE = 'PayPal asked for a shipping address, and this cart no longer needs one'

        ##
        # Where an express order's update writes, in PayPal's JSON Patch
        # paths. The gem's orders have one purchase unit, which PayPal names
        # +default+.
        #
        EXPRESS_AMOUNT_PATH = "/purchase_units/@reference_id=='default'/amount"
        EXPRESS_OPTIONS_PATH = "/purchase_units/@reference_id=='default'/shipping/options"

        ##
        # Where a card order's delivery name and address are written, followed
        # by +/name+ or +/address+.
        #
        DELIVERY_PATH = "/purchase_units/@reference_id=='default'/shipping"

        ##
        # Why PayPal refused a capture, as Spree 6.1 sorts failed payments
        # ({Spree::PaymentResponse::FAILURE_KINDS}), by PayPal's issue code.
        # An issue not listed, or none, is recorded as +provider_error+: PayPal
        # gave no reason that blames the buyer's bank, and an unexplained
        # refusal is more often the store's PayPal setup.
        #
        PAYPAL_FAILURE_KINDS = {
          'CARD_EXPIRED' => :expired_card,
          'INSTRUMENT_DECLINED' => :declined,
          'TRANSACTION_REFUSED' => :declined,
          'PAYER_CANNOT_PAY' => :declined,
          'PAYER_ACTION_REQUIRED' => :action_required,
          'PAYEE_ACCOUNT_RESTRICTED' => :provider_account_error,
          'PAYEE_ACCOUNT_LOCKED_OR_CLOSED' => :provider_account_error,
          'PAYEE_ACCOUNT_INVALID' => :provider_account_error,
          'PAYEE_NOT_ENABLED_FOR_CARD_PROCESSING' => :provider_account_error
        }.freeze

        ##
        # Why the card processor declined a capture PayPal reports +DECLINED+
        # or +FAILED+, by the capture's +processor_response.response_code+, as
        # PayPal names them ({PaypalServerSdk::ProcessorResponseCode}). A code not listed, or a
        # capture with none (a PayPal balance, not a card), is +declined+.
        #
        PAYPAL_PROCESSOR_FAILURE_KINDS = {
          '5120' => :insufficient_funds, # INSUFFICIENT_FUNDS
          '5400' => :expired_card, # EXPIRED_CARD
          '5110' => :incorrect_cvc, # CVV2_FAILURE
          '00N7' => :incorrect_cvc, # CVV2_FAILURE_POSSIBLE_RETRY_WITH_CVV
          '1330' => :incorrect_number, # INVALID_ACCOUNT
          '9520' => :lost_or_stolen, # LOST_OR_STOLEN
          '9500' => :risk_rule # SUSPECTED_FRAUD
        }.freeze

        ##
        # @return [TrueClass, FalseClass]
        #
        def session_required?
          true
        end

        ##
        # @return [Class]
        #
        def payment_session_class
          Spree::PaymentSessions::PaypalMerchant
        end

        ##
        # Creates a PayPal order and persists a payment session for it.
        #
        # The owner's earlier PayPal sessions are canceled first, so a stale
        # tab cannot pay for the same cart a second time.
        #
        # Also requests a Card Fields client token. Failure is non-fatal —
        # the wallet / Apple Pay buttons still work without it.
        #
        # An express session (+external_data+ +express+ is +true+) creates an
        # order the buyer completes in PayPal's popup: PayPal collects the
        # address, and the cart's delivery rates are its shipping options. The
        # session keeps +express: true+ ({Spree::PaymentSessions::PaypalMerchant#express?}).
        # On a cart of downloads (+digital?+) PayPal is asked for no address
        # and offered no delivery, and the session also keeps +shipping: false+
        # ({Spree::PaymentSessions::PaypalMerchant#no_shipping?}). Nothing else
        # the client sends is stored.
        #
        # @param order [Spree::Cart, Spree::Order] the session's owner; a cart during checkout
        # @param amount [Numeric, NilClass] defaults to the owner's total less store credits
        # @param external_data [Hash, ActionController::Parameters] read for +express+ only,
        #   under a string or symbol key
        # @return [Spree::PaymentSessions::PaypalMerchant]
        # @raise [Spree::Core::GatewayError] when nothing is due, this method is
        #   set to capture later, the owner has already paid with PayPal, or
        #   PayPal fails
        #
        def create_payment_session(order:, amount: nil, external_data: {}, **_unused)
          owner = order
          total = amount.presence || owner.total_minus_store_credits
          express = express_requested?(external_data)
          no_shipping = express && owner.digital?

          raise Spree::Core::GatewayError, 'PayPal cannot take a payment of zero' unless total.to_d.positive?

          ensure_captures_at_checkout!

          protect_from_error do
            retire_open_sessions(owner)

            order_presenter = OrderPresenter.new(owner, amount: total, express: express, no_shipping: no_shipping,
                                                        always_request_3d_secure: always_request_3d_secure?,
                                                        statement_name: (owner.store&.name if preferred_store_name_on_statements))
            paypal_response = client.orders.create_order(order_presenter.to_json)

            session_data = paypal_response.data.as_json

            # The client id the storefront loads PayPal's JS SDK with. It must
            # be the same app as the client secret that created the order, so
            # it comes from this payment method rather than storefront config.
            # PayPal client ids are public: the SDK puts them in its URL.
            session_data['client_id'] = preferred_client_id
            session_data['enable_apple_pay'] = apple_pay_enabled?
            session_data['enable_card_fields'] = card_fields_enabled?
            session_data['express'] = true if express
            session_data['shipping'] = false if no_shipping

            if card_fields_enabled?
              client_token = generate_client_token
              session_data['client_token'] = client_token if client_token.present?
            end

            payment_session_class.create!(
              owner: owner,
              payment_method: self,
              amount: total,
              currency: owner.currency,
              status: 'pending',
              external_id: paypal_response.data.id,
              customer: owner.customer,
              external_data: session_data
            )
          end
        end

        ##
        # Brings an express session's PayPal order in step with its cart; any
        # other session is fixed once its PayPal order exists.
        #
        # An express session ({Spree::PaymentSessions::PaypalMerchant#express?})
        # follows the cart while the buyer changes the address or the delivery
        # in PayPal's popup. The update is built from the cart, never from
        # the client: PayPal's order gets the amount due, with the breakdown
        # {OrderPresenter#purchase_amount} sends, and the cart's delivery rates
        # as its shipping options ({OrderPresenter#shipping_options}), when it
        # can offer them. The session's amount becomes the amount due. A
        # session that is no longer pending, or a cart with no delivery rate
        # for its address, is refused before PayPal is asked. A session with
        # nothing to ship ({Spree::PaymentSessions::PaypalMerchant#no_shipping?})
        # gets the amount alone, and needs no delivery. A cart that changed
        # between downloads only and something to ship is refused, and the
        # session stays pending: the storefront creates a new one for the new
        # amount.
        #
        # Any other session changes nothing. Its amount is the PayPal order's,
        # and the payment records it, so a different amount is refused: the
        # storefront creates a new session for the new amount.
        #
        # An +amount+, when sent, must be what is due (an express session's
        # cart, or any other session's own amount): it is checked, never
        # applied.
        #
        # +external_data+ is ignored. The gem writes every key the storefront
        # reads (+id+, +status+, +client_id+, +client_token+,
        # +enable_apple_pay+, +enable_card_fields+, +express+, +shipping+), and settlement reads
        # PayPal's own order (+purchase_units+, +payment_source+), so no key
        # is the client's to write.
        #
        # @param payment_session [Spree::PaymentSessions::PaypalMerchant]
        # @param amount [Numeric, String, NilClass]
        # @return [NilClass]
        # @raise [Spree::Core::GatewayError] when the amount is not what is
        #   due, an express session is no longer pending, its cart has no
        #   delivery for its address, or its cart no longer matches whether
        #   PayPal was asked for an address, or PayPal fails
        #
        def update_payment_session(payment_session:, amount: nil, **_external_data)
          return update_express_order(payment_session, amount) if payment_session.express?
          return if amount.blank? || amount.to_d == payment_session.amount.to_d

          raise Spree::Core::GatewayError, AMOUNT_CHANGE_MESSAGE
        end

        ##
        # Captures the PayPal order and settles its payment on the session's
        # owner, through Spree's shared settlement path.
        #
        # Reads the capture, not the order (PayPal can report an order as
        # COMPLETED whose capture was declined):
        # - COMPLETED settles a captured payment;
        # - PENDING settles a payment that stays pending until PayPal's
        #   capture webhook;
        # - anything else, or no capture, fails the session with no payment.
        #
        # Does not complete the cart — that is handled by Carts::Complete.
        #
        # A card whose bank was asked to confirm it (3-D Secure) and didn't is
        # not charged: the session fails as for any declined card
        # ({CardAuthentication}).
        #
        # A card order first gets the cart's delivery name and address, when
        # the buyer corrected them after it was made ({#update_delivery_address}).
        #
        # An express session ({Spree::PaymentSessions::PaypalMerchant#express?})
        # whose PayPal order has no capture yet first gets what the buyer gave
        # PayPal written onto its cart ({ApplyExpressDetails}): the address,
        # the email when the cart has none, and the delivery chosen in
        # PayPal's popup. The amount check then compares PayPal's amount with
        # what that cart owes. When the details cannot be written (Spree
        # refuses the address, or the chosen delivery is not offered for it),
        # the cart is left as it was, the session fails and nothing is
        # captured. A second confirm of the same PayPal order finds the
        # details written and changes nothing. A PayPal order that already
        # has a capture is settled as it is, with nothing written.
        #
        # An express session with nothing to ship
        # ({Spree::PaymentSessions::PaypalMerchant#no_shipping?}) writes only
        # an email, when the cart has none: the signed-in customer's own, else
        # the payer's. An express session whose
        # cart changed between downloads only and something to ship fails the
        # same way, before anything is written or captured.
        #
        # Only a refusal fails the session: PayPal's, a changed amount, or
        # express details that cannot be written. From Spree 6.1, PayPal's
        # refusal is also kept as a failed payment with PayPal's reason; the
        # others record none ({#fail_session}). When the outcome is unknown
        # (no answer, a server error, an answer that cannot be read, a rate
        # limit), PayPal may have captured anyway, so the session stays
        # pending: a retry reads the order first and settles a capture that
        # went through.
        #
        # @param payment_session [Spree::PaymentSessions::PaypalMerchant]
        # @param params [Hash] not used
        # @return [Spree::PaymentSessions::PaypalMerchant]
        # @raise [Spree::Core::GatewayError] when the session can no longer be
        #   used, an express session's details cannot be written, the amount
        #   due has changed, PayPal refuses, or the outcome is unknown
        #
        def complete_payment_session(payment_session:, **_unused)
          ensure_session_completable!(payment_session)

          response = fetch_paypal_order(payment_session.external_id)
          paypal_order = response.data.as_json
          if payment_session_class.paypal_capture_in(paypal_order).blank?
            return payment_session if authentication_declined?(payment_session, paypal_order)

            apply_express_details!(payment_session, paypal_order) if payment_session.express?
            ensure_amount_matches!(payment_session, response)
            update_delivery_address(payment_session, paypal_order)
            response = capture_paypal_order(payment_session.external_id)
          end

          payment_session.store_paypal_order!(response.data.as_json)

          case payment_session.paypal_capture_status
          when 'COMPLETED' then settle_session!(payment_session, captured: true)
          when 'PENDING' then settle_session!(payment_session, captured: false)
          when 'DECLINED', 'FAILED' then fail_session(payment_session, decline: capture_decline(payment_session))
          else fail_session(payment_session)
          end

          payment_session
        rescue PaypalServerSdk::APIException => e
          fail_session(payment_session, decline: api_decline(e)) if paypal_refusal?(e)
          raise Spree::Core::GatewayError, "PayPal API error: #{paypal_error_text(e)}"
        rescue *UNKNOWN_OUTCOME_ERRORS => e
          raise Spree::Core::GatewayError, unknown_outcome_message(e)
        end

        ##
        # Cancels a session nobody is going to complete.
        #
        # With CAPTURE intent no money moves until this gateway captures, so a
        # PayPal order without a paid capture can be dropped. One whose capture
        # is COMPLETED, PENDING or PARTIALLY_REFUNDED has been paid, and is
        # refused.
        #
        # A timeout, an outage or rejected credentials is raised as itself, not
        # as a refusal, so the caller can ask again.
        #
        # @param payment_session [Spree::PaymentSessions::PaypalMerchant]
        # @return [TrueClass, FalseClass] whether the session was canceled
        # @raise [Spree::Core::GatewayError] when the PayPal order has been paid
        #
        def cancel_payment_session(payment_session:)
          response = fetch_paypal_order(payment_session.external_id)
          capture = payment_session_class.paypal_capture_in(response.data.as_json)

          if payment_session_class::PAID_CAPTURE_STATUSES.include?(capture&.dig('status'))
            raise Spree::Core::GatewayError, 'PayPal has already taken payment for this session'
          end

          payment_session.cancel
        rescue PaypalServerSdk::APIException => e
          # PayPal has no such order for these credentials, so it can never be paid.
          raise unless e.response_code == 404

          payment_session.cancel
        end

        ##
        # Reads a PayPal order, including its captures and refunds.
        #
        # @param paypal_order_id [String]
        # @return [PaypalServerSdk::ApiResponse]
        #
        def fetch_paypal_order(paypal_order_id)
          client.orders.get_order('id' => paypal_order_id, 'prefer' => 'return=representation')
        end

        ##
        # Reads a PayPal capture, which names its order.
        #
        # @param capture_id [String]
        # @return [PaypalServerSdk::ApiResponse]
        #
        def fetch_paypal_capture(capture_id)
          client.payments.get_captured_payment('capture_id' => capture_id)
        end

        ##
        # Whether PayPal definitely refused the request. A server error, or a
        # client error in {AMBIGUOUS_CLIENT_ERROR_STATUSES}, leaves the outcome
        # unknown, and asking again later may succeed.
        #
        # @param error [PaypalServerSdk::APIException]
        # @return [TrueClass, FalseClass]
        #
        def paypal_refusal?(error)
          status = error.response_code.to_i
          status.between?(400, 499) && AMBIGUOUS_CLIENT_ERROR_STATUSES.exclude?(status)
        end

        ##
        # Parses an incoming PayPal webhook into a payment-session action.
        #
        # Returns nil, so nothing is enqueued, for an event the gem does not
        # settle ({WEBHOOK_ACTIONS}), for a PayPal order that has no session
        # with this method, and for a session settled before Spree 6 (see
        # {#settled_before_spree_6?}).
        #
        # A refund ({REFUND_EVENT}) also returns nil, once the signature has
        # been checked: the gem enqueues {SyncRefundsJob} for the payment of
        # this method the refund is about, if it knows one.
        #
        # @param raw_body [String]
        # @param headers [Hash]
        # @return [Hash, NilClass]
        # @raise [Spree::PaymentMethod::WebhookSignatureError] when the signature is invalid
        #
        def parse_webhook_event(raw_body, headers)
          verify_webhook_signature!(raw_body, headers)

          event = JSON.parse(raw_body).with_indifferent_access
          resource = event[:resource] || {}
          return sync_refunds_later(resource) if event[:event_type] == REFUND_EVENT

          action = WEBHOOK_ACTIONS[event[:event_type]]
          return nil unless action

          paypal_order_id = resource.dig('supplementary_data', 'related_ids', 'order_id')
          return nil unless paypal_order_id

          payment_session = Spree::PaymentSessions::PaypalMerchant.find_by(payment_method: self, external_id: paypal_order_id)
          return nil unless payment_session
          return nil if settled_before_spree_6?(payment_session, resource['id'])

          # Names the event only: a caller merges this into the payment's metadata.
          metadata = { paypal_event_id: event[:id], paypal_event_type: event[:event_type] }
          { action: action, payment_session: payment_session, metadata: metadata }
        end

        private

        ##
        # Enqueues {SyncRefundsJob} for the payment a PayPal refund is about.
        # The refund only names the payment: the job reads its refunds from
        # PayPal.
        #
        # @param refund [Hash] the event's resource, a PayPal refund
        # @return [NilClass] so Spree enqueues no payment-session action
        #
        def sync_refunds_later(refund)
          payment = payment_for_paypal_refund(refund)
          SyncRefundsJob.set(wait: SyncRefundsJob::WAIT).perform_later(payment_id: payment.id) if payment

          nil
        end

        ##
        # The payment of this method a PayPal refund is about. The refund links
        # up to its capture, and may name its order. A payment settled on Spree
        # 6 holds the PayPal order id as its response code and the capture id
        # on its metadata; one taken on 5.x holds the capture id as its
        # response code.
        #
        # Response codes are searched first. The metadata is searched only
        # when none matches: its expression has no index, so it reads every
        # payment of the method.
        #
        # @param refund [Hash] a PayPal refund, as JSON
        # @return [Spree::Payment, NilClass]
        #
        def payment_for_paypal_refund(refund)
          related_ids = refund.dig('supplementary_data', 'related_ids') || {}
          capture_id = PaypalMerchant.linked_id(refund['links'], rel: 'up', path: 'v2/payments/captures').presence ||
                       related_ids['capture_id'].presence
          response_codes = [related_ids['order_id'].presence, capture_id].compact
          return if response_codes.empty?

          payments = Spree::Payment.where(payment_method_id: id).order(:id)
          payment = payments.find_by(response_code: response_codes)
          return payment if payment || capture_id.nil?

          payments.find_by(recorded_capture_id_sql, capture_id)
        end

        ##
        # Matches the capture id Spree 6 settlement records on a payment's
        # metadata, which is jsonb on PostgreSQL and json elsewhere. The
        # expressions are the ones Spree's own metadata specs use.
        #
        # @return [String] SQL with one bind for the capture id
        #
        def recorded_capture_id_sql
          column = "#{Spree::Payment.quoted_table_name}.#{Spree::Payment.connection.quote_column_name('metadata')}"

          if Spree::Payment.connection.adapter_name.match?(/postg/i)
            "#{column}->>'paypal_capture_id' = ?"
          else
            "JSON_EXTRACT(#{column}, '$.paypal_capture_id') = ?"
          end
        end

        ##
        # PayPal captures at checkout. Only this method's own capture method
        # can refuse it: a store-wide default never switches PayPal off.
        #
        # @raise [Spree::Core::GatewayError]
        #
        def ensure_captures_at_checkout!
          return if capture_method.blank? || capture_method == 'checkout'

          raise Spree::Core::GatewayError,
                "PayPal captures at checkout; capture method #{capture_method} is not supported"
        end

        ##
        # Whether the storefront asked for an express session: +express+ is
        # the boolean +true+. The Store API passes JSON, so the key is a
        # string; a Ruby caller may use a symbol.
        #
        # @param external_data [Hash, ActionController::Parameters, NilClass]
        # @return [TrueClass, FalseClass]
        #
        def express_requested?(external_data)
          return false if external_data.blank?

          (external_data['express'] || external_data[:express]) == true
        end

        ##
        # PATCHes an express session's PayPal order to match its cart, then
        # sets the session's amount to what is due ({#update_payment_session}).
        #
        # Shipping options are sent only when the presenter offers some (it
        # offers none when the breakdown cannot carry them); otherwise the
        # amount is sent alone, and it includes the cart's own delivery.
        #
        # The amount is a +replace+: every order has one. The options are an
        # +add+, because an order created before the cart had an address has
        # no options yet, and JSON Patch's +replace+ needs the member to
        # exist. An +add+ sets an object member whether or not it exists, and
        # PayPal accepts both operations on +shipping.options+.
        #
        # @param payment_session [Spree::PaymentSessions::PaypalMerchant] an express session
        # @param amount [Numeric, String, NilClass] checked against what is due
        # @return [NilClass]
        # @raise [Spree::Core::GatewayError]
        #
        def update_express_order(payment_session, amount)
          raise Spree::Core::GatewayError, 'This PayPal payment session can no longer change' unless payment_session.pending?

          ensure_express_kind_matches!(payment_session)
          owner = payment_session.owner
          no_shipping = payment_session.no_shipping?
          if !no_shipping && !owner.fulfillments.joins(:delivery_rates).exists?
            raise Spree::Core::GatewayError, 'PayPal cannot be offered a delivery for this address'
          end

          due = owner.total_minus_store_credits
          raise Spree::Core::GatewayError, AMOUNT_CHANGE_MESSAGE if amount.present? && amount.to_d != due.to_d

          order_presenter = OrderPresenter.new(owner, amount: due, express: true, no_shipping: no_shipping)
          operations = [paypal_patch(PaypalServerSdk::PatchOp::REPLACE, EXPRESS_AMOUNT_PATH, order_presenter.purchase_amount)]
          if order_presenter.shipping_options.any?
            operations << paypal_patch(PaypalServerSdk::PatchOp::ADD, EXPRESS_OPTIONS_PATH, order_presenter.shipping_options)
          end

          protect_from_error { client.orders.patch_order('id' => payment_session.external_id, 'body' => operations) }
          payment_session.update!(amount: due)

          nil
        end

        ##
        # @param operation [String] a {PaypalServerSdk::PatchOp}
        # @param path [String] a JSON Patch path in a PayPal order
        # @param value [Object] what PayPal writes there
        # @return [PaypalServerSdk::Patch]
        #
        def paypal_patch(operation, path, value)
          PaypalServerSdk::Patch.new(op: operation, path: path, value: value)
        end

        ##
        # Cancels the owner's earlier PayPal sessions before a new one opens.
        # A completed session means the owner already has its payment, so
        # nothing is replaced.
        #
        # @param owner [Spree::Cart, Spree::Order]
        # @raise [Spree::Core::GatewayError] when the owner has already paid
        #
        def retire_open_sessions(owner)
          sessions = owner.payment_sessions.where(payment_method: self)
          raise Spree::Core::GatewayError, 'This cart has already been paid with PayPal' if sessions.exists?(status: 'completed')

          # A failed confirm leaves its PayPal order payable, so it is retired too.
          open_sessions = sessions.active.order(:id).to_a + sessions.where(status: 'failed').order(:id).to_a
          open_sessions.each { |payment_session| cancel_payment_session(payment_session: payment_session) }
        end

        ##
        # Never captures for a session that can no longer be used, such as one
        # a stale browser tab still holds: it was canceled, it failed, or its
        # owner has already been placed as an order.
        #
        # @raise [Spree::Core::GatewayError]
        #
        def ensure_session_completable!(payment_session)
          if payment_session.canceled? || payment_session.failed?
            raise Spree::Core::GatewayError, "PayPal payment session is #{payment_session.status} and can no longer be completed"
          end
          return if payment_session.order.blank?

          raise Spree::Core::GatewayError, 'PayPal payment session belongs to an order that has already been placed'
        end

        ##
        # Captures the PayPal order. When PayPal says it is already captured
        # (a double-submitted confirm, or a retry after an unanswered capture),
        # the order is read back instead, so that capture settles like any other.
        #
        # @param paypal_order_id [String]
        # @return [PaypalServerSdk::ApiResponse]
        #
        def capture_paypal_order(paypal_order_id)
          client.orders.capture_order('id' => paypal_order_id, 'prefer' => 'return=representation')
        rescue PaypalServerSdk::ErrorException => e
          raise unless paypal_issue?(e, 'ORDER_ALREADY_CAPTURED')

          fetch_paypal_order(paypal_order_id)
        end

        ##
        # @param error [PaypalServerSdk::ErrorException]
        # @param issue [String] a PayPal error issue code
        # @return [TrueClass, FalseClass]
        #
        def paypal_issue?(error, issue)
          details = error.details
          details.is_a?(Array) && details.any? { |detail| detail.respond_to?(:issue) && detail.issue == issue }
        end

        ##
        # Settles the session's payment, then completes the session.
        #
        # @param captured [TrueClass, FalseClass] false leaves the payment pending
        #
        def settle_session!(payment_session, captured:)
          payment_session.process if payment_session.can_process?

          payment = payment_session.settle_payment!(captured: captured)
          create_profile(payment) if payment.present?

          payment_session.complete unless payment_session.completed?
        end

        ##
        # Writes the details the buyer gave PayPal onto an express session's
        # cart ({ApplyExpressDetails}), then reads the cart again for the
        # amount check. Anything that stops the write fails the session before
        # PayPal is asked to capture.
        #
        # @param payment_session [Spree::PaymentSessions::PaypalMerchant] an express session
        # @param paypal_order [Hash] its approved PayPal order, as JSON
        # @raise [Spree::Core::GatewayError] when Spree refuses the address,
        #   the delivery chosen in PayPal is not offered for it, or the cart
        #   no longer matches whether PayPal was asked for an address
        #
        def apply_express_details!(payment_session, paypal_order)
          ensure_express_kind_matches!(payment_session)
          ApplyExpressDetails.new(owner: payment_session.owner, paypal_order: paypal_order,
                                  no_shipping: payment_session.no_shipping?).call
          payment_session.owner.reload
        rescue StandardError
          fail_session(payment_session)
          raise
        end

        ##
        # Refuses an express session whose cart changed after PayPal's order
        # was made: it now holds only downloads and PayPal was asked for an
        # address, or it now has something to ship and PayPal was asked for
        # none. A buyer must never pay for a parcel with no address to send
        # it to.
        #
        # @param payment_session [Spree::PaymentSessions::PaypalMerchant] an express session
        # @raise [Spree::Core::GatewayError]
        #
        def ensure_express_kind_matches!(payment_session)
          digital = payment_session.owner.digital?
          return if digital == payment_session.no_shipping?

          raise Spree::Core::GatewayError, digital ? EXPRESS_NO_LONGER_SHIPS_MESSAGE : EXPRESS_NOW_SHIPS_MESSAGE
        end

        ##
        # Fails the session when the buyer's bank was asked to confirm the card
        # (3-D Secure) and didn't. PayPal would still capture, at the store's
        # own risk. An express session is no exception: the storefront says
        # which sessions are express.
        #
        # @param payment_session [Spree::PaymentSessions::PaypalMerchant]
        # @param paypal_order [Hash] its PayPal order, not captured yet, as JSON
        # @return [TrueClass, FalseClass]
        #
        def authentication_declined?(payment_session, paypal_order)
          decline = CardAuthentication.new(paypal_order).decline
          return false unless decline

          fail_session(payment_session, decline: decline)
          true
        end

        ##
        # Gives a card order the cart's delivery name and address before it is
        # captured, when they are no longer the ones it was made with. The
        # card form stays open while the buyer corrects them, and PayPal keeps
        # what it was sent first.
        #
        # Only what differs is sent. PayPal returns a name and address as they
        # were sent, so an order nobody corrected is left alone.
        #
        # Only a card order is changed. In a PayPal wallet the buyer approved
        # the address in PayPal's own window. So did the buyer of an express order,
        # even one paid by card there. An order made with no address gets none.
        #
        # The address is PayPal's record of the delivery, not a condition of
        # the payment, so a change PayPal refuses or never answers is logged
        # and the payment goes on.
        #
        # @param payment_session [Spree::PaymentSessions::PaypalMerchant]
        # @param paypal_order [Hash] its PayPal order, not captured yet, as JSON
        #
        def update_delivery_address(payment_session, paypal_order)
          return if payment_session.express? || !paypal_order.dig('payment_source', 'card')

          delivery = paypal_order.dig('purchase_units', 0, 'shipping')
          return if delivery.blank? || delivery['address'].blank?

          corrected = OrderPresenter.new(payment_session.owner).delivery_fields.reject do |part, fields|
            fields.all? { |field, value| delivery.dig(part, field).to_s == value }
          end
          return if corrected.empty?

          operations = corrected.map { |part, fields| paypal_patch(PaypalServerSdk::PatchOp::ADD, "#{DELIVERY_PATH}/#{part}", fields) }
          client.orders.patch_order('id' => payment_session.external_id, 'body' => operations)
        rescue PaypalServerSdk::APIException => e
          log_delivery_address_kept(payment_session, paypal_issues(e).join(', ').presence || "HTTP #{e.response_code}")
        rescue *UNKNOWN_OUTCOME_ERRORS => e
          log_delivery_address_kept(payment_session, e.class.name)
        end

        # Names the order and the reason only, never the address.
        def log_delivery_address_kept(payment_session, reason)
          Rails.logger.warn('[spree-paypal_merchant] PayPal may still hold the earlier delivery address ' \
                            "on order #{payment_session.external_id} (#{reason}); taking the payment")
        end

        ##
        # Refuses to capture a PayPal order whose amount no longer matches what
        # is due — e.g. a gift card was applied, or the cart changed, after the
        # PayPal order was created. Capturing would take the stale amount; the
        # storefront recreates the session instead.
        #
        # @raise [Spree::Core::GatewayError]
        #
        def ensure_amount_matches!(payment_session, fetched)
          value = fetched.data.as_json.dig('purchase_units', 0, 'amount', 'value')
          return if value.blank?

          due = payment_session.owner.total_minus_store_credits
          return if value.to_d == due.to_d

          fail_session(payment_session)
          raise Spree::Core::GatewayError,
                "PayPal order amount #{value} does not match the amount due #{due}"
        end

        ##
        # Fails the session, if it still can fail.
        #
        # From Spree 6.1, failing a session also keeps the attempt as a failed
        # payment, which the failed payments report counts. That is right for
        # a decline, so one is passed with PayPal's reason. A session failed
        # for anything else (express details Spree refuses, an amount no
        # longer due, a PayPal order with no capture) took no money and was
        # declined by nobody, so it records no payment. Before 6.1 the session
        # is only failed.
        #
        # @param payment_session [Spree::PaymentSessions::PaypalMerchant]
        # @param decline [Hash, NilClass] for a decline: +failure_kind+,
        #   +reason+, +reason_code+ and +reference+, as
        #   {Spree::PaymentSession#fail} takes them from 6.1
        #
        def fail_session(payment_session, decline: nil)
          return unless payment_session.can_fail?
          return payment_session.fail unless session_fail_records_attempt?

          if decline
            payment_session.fail(**decline)
          else
            payment_session.fail(record_attempt: false)
          end
        end

        # Whether this Spree's PaymentSession#fail keeps the attempt as a
        # failed payment (Spree 6.1 and later). Earlier, #fail is the state
        # machine's event, which takes no keywords.
        def session_fail_records_attempt?
          Spree::PaymentSession.instance_method(:fail).parameters.any? { |_type, name| name == :record_attempt }
        end

        # A capture PayPal reports DECLINED or FAILED inside the order, with
        # the card processor's code when there is one.
        def capture_decline(payment_session)
          status = payment_session.paypal_capture_status
          processor_code = payment_session.paypal_capture&.dig('processor_response', 'response_code').presence
          {
            failure_kind: PAYPAL_PROCESSOR_FAILURE_KINDS.fetch(processor_code, :declined),
            reason: "PayPal did not take this payment (capture #{status}).",
            reason_code: processor_code || status,
            reference: payment_session.paypal_capture_id
          }
        end

        # A capture PayPal refused with a client error ({#paypal_refusal?}).
        def api_decline(error)
          issue = paypal_issues(error).first
          {
            failure_kind: PAYPAL_FAILURE_KINDS.fetch(issue, :provider_error),
            reason: paypal_error_text(error),
            reason_code: issue
          }
        end

        def paypal_issues(error)
          details = error.try(:details)
          return [] unless details.is_a?(Array)

          details.filter_map { |detail| detail.try(:issue).presence }
        end

        ##
        # Whether the session was settled before Spree 6. Payments taken on
        # 5.x are keyed on the PayPal capture id, not the order id, so Spree 6
        # cannot link them to their session, and an event delivered late would
        # settle the order a second time.
        #
        # @param payment_session [Spree::PaymentSessions::PaypalMerchant]
        # @param capture_id [String, NilClass] the capture the event is about
        # @return [TrueClass, FalseClass]
        #
        def settled_before_spree_6?(payment_session, capture_id)
          return false unless payment_session.completed? && capture_id.present?

          payment_session.owner.payments.exists?(payment_method: self, response_code: capture_id)
        end

        def verify_webhook_signature!(raw_body, headers)
          if preferred_webhook_secret.blank?
            return if Rails.env.local?

            raise Spree::PaymentMethod::WebhookSignatureError,
                  'PayPal webhook_secret is not configured'
          end

          transmission_id = headers['HTTP_PAYPAL_TRANSMISSION_ID'] || headers['PAYPAL-TRANSMISSION-ID']
          transmission_time = headers['HTTP_PAYPAL_TRANSMISSION_TIME'] || headers['PAYPAL-TRANSMISSION-TIME']
          cert_url = headers['HTTP_PAYPAL_CERT_URL'] || headers['PAYPAL-CERT-URL']
          auth_algo = headers['HTTP_PAYPAL_AUTH_ALGO'] || headers['PAYPAL-AUTH-ALGO']
          transmission_sig = headers['HTTP_PAYPAL_TRANSMISSION_SIG'] || headers['PAYPAL-TRANSMISSION-SIG']

          raise Spree::PaymentMethod::WebhookSignatureError, 'Missing PayPal webhook headers' unless transmission_id && transmission_sig

          token = obtain_access_token

          uri = URI("#{api_base}/v1/notifications/verify-webhook-signature")

          payload = {
            auth_algo: auth_algo,
            cert_url: cert_url,
            transmission_id: transmission_id,
            transmission_sig: transmission_sig,
            transmission_time: transmission_time,
            webhook_id: preferred_webhook_secret,
            webhook_event: JSON.parse(raw_body)
          }

          http = Net::HTTP.new(uri.host, uri.port)
          http.use_ssl = true
          http.open_timeout = 5
          http.read_timeout = 10
          request = Net::HTTP::Post.new(uri.path, {
                                          'Content-Type' => 'application/json',
                                          'Authorization' => "Bearer #{token}"
                                        })
          request.body = payload.to_json

          response = http.request(request)
          raise Spree::PaymentMethod::WebhookSignatureError, "Webhook verification failed: HTTP #{response.code}" unless http_success?(response)

          result = JSON.parse(response.body)

          raise Spree::PaymentMethod::WebhookSignatureError, 'Invalid webhook signature' unless result['verification_status'] == 'SUCCESS'
        rescue Spree::PaymentMethod::WebhookSignatureError
          raise
        rescue *OWN_REQUEST_ERRORS => e
          raise Spree::PaymentMethod::WebhookSignatureError, "Webhook verification failed: #{e.message}"
        end

        def obtain_access_token
          uri = URI("#{api_base}/v1/oauth2/token")

          http = Net::HTTP.new(uri.host, uri.port)
          http.use_ssl = true
          http.open_timeout = 5
          http.read_timeout = 10
          request = Net::HTTP::Post.new(uri.path, { 'Content-Type' => 'application/x-www-form-urlencoded' })
          request.basic_auth(preferred_client_id, preferred_client_secret)
          request.body = 'grant_type=client_credentials'

          response = http.request(request)
          return nil unless http_success?(response)

          JSON.parse(response.body)['access_token']
        end

        ##
        # Short-lived client token for Card Fields. Returns nil on failure.
        #
        # @return [String, NilClass]
        #
        def generate_client_token
          token = obtain_access_token
          return nil if token.blank?

          uri = URI("#{api_base}/v1/identity/generate-token")

          http = Net::HTTP.new(uri.host, uri.port)
          http.use_ssl = true
          http.open_timeout = 5
          http.read_timeout = 10
          request = Net::HTTP::Post.new(uri.path, {
                                          'Content-Type' => 'application/json',
                                          'Accept-Language' => 'en_US',
                                          'Authorization' => "Bearer #{token}"
                                        })

          response = http.request(request)
          return nil unless http_success?(response)

          JSON.parse(response.body)['client_token']
        rescue *OWN_REQUEST_ERRORS => e
          Rails.logger.warn("[spree-paypal_merchant] client token generation failed: #{e.message}")
          nil
        end

        def api_base
          preferred_test_mode ? 'https://api-m.sandbox.paypal.com' : 'https://api-m.paypal.com'
        end

        def http_success?(response)
          response.code.to_i.between?(200, 299)
        end
      end
    end
  end
end
