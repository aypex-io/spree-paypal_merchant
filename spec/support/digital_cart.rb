# frozen_string_literal: true

##
# Carts of downloads, which Spree's +digital?+ reports as needing no shipping:
# every line is a product in the store's digital delivery profile.
#
module DigitalCart
  ##
  # @param attributes [Hash] passed to the cart factory
  # @return [Spree::Cart] one digital line, priced and totalled
  #
  def create_digital_cart(**attributes)
    create(:cart_with_line_items, line_items_count: 0, **attributes).tap do |cart|
      add_digital_line(cart)
    end
  end

  ##
  # @param cart [Spree::Cart]
  # @return [Spree::Cart] the cart, reloaded with fresh totals
  #
  def add_digital_line(cart)
    product = create(:digital_product, store: cart.store)
    add_line(cart, product)
  end

  ##
  # A product that needs shipping, so the cart is no longer download-only.
  #
  # @param cart [Spree::Cart]
  # @return [Spree::Cart] the cart, reloaded with fresh totals
  #
  def add_physical_line(cart)
    add_line(cart, create(:product, store: cart.store))
  end

  private

  def add_line(cart, product)
    create(:line_item, cart: cart, variant: product.default_variant, currency: cart.currency)
    cart.reload
    cart.rebuild_fulfillments!
    cart.set_fulfillments_cost
    cart.recalculate_totals!
    cart.reload
  end
end

RSpec.configure { |config| config.include DigitalCart }
