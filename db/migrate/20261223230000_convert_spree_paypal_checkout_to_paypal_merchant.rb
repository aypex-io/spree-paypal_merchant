# frozen_string_literal: true

# Moves a shop from Spree's own PayPal gem (spree_paypal_checkout) to this one.
#
# Rows that gem made name its classes, which are gone once it leaves the
# Gemfile, and Rails can't load a row whose class is gone. Spree loads every
# payment method in a store's list, deleted ones included, to add a new one,
# so a single leftover row stops a store adding any payment method.
#
# This points those rows at this gem's classes and carries their settings
# across, so the shop keeps its PayPal method, keys, webhook and history. Rows
# are chosen by the old class names only: payments, and rows already on this
# gem's classes, are never changed, and nothing is deleted.
class ConvertSpreePaypalCheckoutToPaypalMerchant < ActiveRecord::Migration[7.2]
  GATEWAY = 'Spree::PaypalMerchant::Gateway'

  TYPES = {
    spree_payment_methods: {
      'SpreePaypalCheckout::Gateway' => GATEWAY,
      'Spree::PaypalCheckout::Gateway' => GATEWAY
    },
    spree_payment_sources: {
      'SpreePaypalCheckout::PaymentSources::Paypal' => 'Spree::PaypalMerchant::PaymentSources::Paypal',
      'Spree::PaypalCheckout::PaymentSources::Paypal' => 'Spree::PaypalMerchant::PaymentSources::Paypal',
      'Spree::PaypalCheckout::PaymentSources::ApplePay' => 'Spree::PaypalMerchant::PaymentSources::ApplePay',
      'Spree::PaypalCheckout::PaymentSources::Card' => 'Spree::PaypalMerchant::PaymentSources::Card'
    },
    spree_payment_sessions: {
      'Spree::PaymentSessions::PaypalCheckout' => 'Spree::PaymentSessions::PaypalMerchant'
    }
  }.freeze

  def up
    ids = old_gateway_ids
    if ids.any? && Object.const_defined?('SpreePaypalCheckout::Gateway')
      raise "Spree's PayPal gem is still installed. Remove spree_paypal_checkout from the Gemfile, " \
            'then run the migrations again. Nothing was changed.'
    end

    # One transaction, also where migrations get none (MySQL), so a stop
    # while carrying settings leaves every row on the old names to run again.
    connection.transaction(requires_new: true) do
      TYPES.each { |table, mapping| retype(table, mapping) }
      carry_settings(ids)
    end
  end

  # Nothing to undo. Two old names became one of this gem's, so a rollback
  # couldn't tell a converted row from the shop's own, and putting the shop's
  # own rows on Spree's gem's classes would stop its PayPal payments.
  def down; end

  private

  def old_gateway_ids
    return [] unless table_exists?(:spree_payment_methods)

    olds = TYPES[:spree_payment_methods].keys.map { |name| quote(name) }.join(', ')
    select_values("SELECT id FROM spree_payment_methods WHERE type IN (#{olds})")
  end

  def retype(table, mapping)
    return unless table_exists?(table) && column_exists?(table, :type)

    mapping.each do |from, to|
      count = update("UPDATE #{table} SET type = #{quote(to)} WHERE type = #{quote(from)}")
      say "#{table}: #{count} #{from} → #{to}"
    end
  end

  # Spree's gem keeps the client ID among the secret settings, which may be
  # encrypted, so it is read through Spree's model; this gem reads it from the
  # plain ones. The webhook it registered is this gem's webhook_secret. The
  # secret settings are left as they are, so no ciphertext is written, and
  # update_columns runs no callbacks.
  def carry_settings(ids)
    Spree::PaymentMethod.unscoped.where(id: ids).find_each do |gateway|
      preferences = (gateway.preferences || {}).with_indifferent_access
      secrets = (gateway.secret_preferences || {}).with_indifferent_access
      unreadable!(gateway) if secrets.any? && !secrets.key?(:client_id) && !secrets.key?(:client_secret)
      old_webhook = preferences.delete(:webhook_id)

      preferences[:client_id] = secrets[:client_id] if preferences[:client_id].blank? && secrets[:client_id].present?
      preferences[:webhook_secret] = old_webhook if preferences[:webhook_secret].blank? && old_webhook.present?

      gateway.update_columns(preferences: preferences.to_hash) # rubocop:disable Rails/SkipsModelValidations
      say "spree_payment_methods: settings carried over for #{gateway.id}"
    end
  end

  # Secret settings that hold neither key were read without the app's
  # encryption keys (or with the wrong ones): carrying them would leave the
  # method with no client ID, and a second run would find nothing to convert.
  def unreadable!(gateway)
    raise "Can't read the secret settings of Spree's PayPal gem's payment method #{gateway.id}. " \
          "Run the migrations with the app's Active Record encryption keys. Nothing was changed."
  end
end
