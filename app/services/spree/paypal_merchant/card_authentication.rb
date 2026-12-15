# frozen_string_literal: true

module Spree
  module PaypalMerchant
    ##
    # The bank's 3-D Secure check on the card of a PayPal order, and whether
    # the payment may go on after it.
    #
    # PayPal reports the result and leaves the decision to the caller: an order
    # whose check failed can still be captured, and the store then bears the
    # loss if the payment was fraudulent. This follows PayPal's table of
    # recommended actions.
    #
    # @see https://developer.paypal.com/docs/checkout/advanced/customize/3d-secure/response-parameters/
    #
    class CardAuthentication
      ##
      # The bank said no: the buyer failed the check, or the bank rejected it
      # and the payment must not be submitted. Refused whatever PayPal says
      # about liability.
      #
      FAILED_STATUSES = %w[N R].freeze

      ##
      # No check was possible, so there was nothing to fail: the bank takes no
      # part in 3-D Secure, its system was down, or the check was bypassed. The
      # liability stays with the store, and PayPal says to go on.
      #
      NOT_CHECKED_ENROLLMENTS = %w[N U B].freeze

      ##
      # @param paypal_order [Hash] a PayPal order as JSON
      #
      def initialize(paypal_order)
        @result = paypal_order.dig('payment_source', 'card', 'authentication_result') || {}
      end

      ##
      # Why the card must not be charged, as {Spree::PaymentSession#fail}
      # takes it from Spree 6.1.
      #
      # @return [Hash, NilClass] nil when the payment may go on, as it may when
      #   the bank was never asked
      #
      def decline
        return if may_go_on?

        {
          failure_kind: failed? ? :authentication_failed : :authentication_required,
          reason: "The buyer's bank did not confirm this card payment (3-D Secure: enrollment #{enrollment || 'none'}, " \
                  "authentication #{status || 'none'}, liability shift #{liability || 'none'}).",
          reason_code: "3DS_#{status || 'NONE'}"
        }
      end

      private

      # A liability PayPal has not documented is refused: nothing says the
      # store is covered.
      def may_go_on?
        return false if failed?

        case liability
        when nil, 'POSSIBLE' then true
        when 'NO' then status.nil? && NOT_CHECKED_ENROLLMENTS.include?(enrollment)
        else false
        end
      end

      def failed?
        FAILED_STATUSES.include?(status)
      end

      def liability
        @result['liability_shift'].presence
      end

      def enrollment
        @result.dig('three_d_secure', 'enrollment_status').presence
      end

      def status
        @result.dig('three_d_secure', 'authentication_status').presence
      end
    end
  end
end
