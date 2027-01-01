# Changelog

## 6.6.0

### Changed

- Two settings have PayPal's own names, so the dashboard labels them as PayPal
  does: `client_secret` is now `secret_key` (**Secret Key**) and
  `webhook_secret` is now `webhook_id` (**Webhook Id**). The dashboard labels a
  setting by its name alone, and under the old name the webhook ID was called a
  signing secret and described as EasyPost's. Nothing to do when upgrading:
  saved values stay where they are, and going back to 6.5.0 works. In code and
  over the API, writing the old names still works, with a deprecation warning.
  The Admin API now returns only the new names.

## 6.5.0

### Added

- `store_name_on_statements` (default off): a buyer's card statement shows the
  store's name instead of the PayPal account's, so stores that share one PayPal
  account can each show their own. It is complete for cards and Apple Pay. For a
  payment from a PayPal account, PayPal puts its own prefix and the account's
  name first, and the store's name only gets what is left of 22 characters. See
  [The name on card statements](README.md#the-name-on-card-statements).

## 6.4.0

### Added

- Switching from Spree's own PayPal gem (`spree_paypal_checkout`) takes no
  hand-written migration. The new `ConvertSpreePaypalCheckoutToPaypalMerchant`
  migration, copied by the install generator, moves that gem's payment
  methods (deleted ones too), payment sources and payment sessions onto this
  gem's classes. It also carries over the client ID and the webhook that gem
  registered. Before, the leftover rows stopped the store adding any payment
  method: Spree loads every method in a store's list to add one, and Rails
  can't load a row whose class is gone. Payments, and rows already on this
  gem's classes, are not changed, and nothing is deleted. The migration stops,
  changing nothing, if Spree's gem is still installed or its secret settings
  can't be read, and rolling it back does nothing. See
  [Switching from Spree's PayPal gem](README.md#switching-from-sprees-paypal-gem).

## 6.3.0

### Added

- `always_request_3d_secure` (default off): PayPal has the buyer's bank confirm
  every card (3-D Secure), not only where the law requires it. With it on, a
  normal payment session's PayPal order is made for a card; whether the PayPal
  wallet or Apple Pay can pay for such an order is untested. It doesn't apply to
  express sessions or to methods with card fields off.

### Fixed

- A card is no longer charged when the buyer's bank was asked to confirm it
  (3-D Secure) and didn't. PayPal reports a failed check but still captures if
  asked, and the gem captured without reading the result, so the store bore the
  loss if the payment was fraudulent. This applies whether or not the new
  setting is on. The session now fails before the capture, following PayPal's
  recommended actions. From Spree 6.1 the attempt is kept as a failed payment:
  `authentication_failed` when the buyer failed the check or the bank rejected
  it, `authentication_required` when it wasn't finished or its result is
  unknown. A payment PayPal made no check for is taken as before.

## 6.2.1

### Fixed

- A delivery name or address corrected after the card form opened now reaches
  PayPal. PayPal kept the one its order was made with, while the order shipped
  to the corrected one. Completing a card payment now updates PayPal's order
  with what changed, just before the capture, so the buyer keeps their card
  details and the storefront has nothing to do. If PayPal refuses the change
  or doesn't answer, a warning is logged and the payment is taken as before.
  PayPal wallet and express orders are unchanged.

## 6.2.0

### Added

- Express checkout on a cart of downloads (`cart.digital?`). The express
  session tells PayPal there is nothing to ship (`NO_SHIPPING`), so PayPal's
  popup asks for no address and offers no delivery, and the session keeps
  `shipping: false`. An update sends the amount alone. Completing it writes
  only an email, and only if the cart has none: a signed-in customer's own
  (where their downloads go), else the PayPal payer's. No address is written,
  not even the customer's saved ones, and nothing that changes the cart's
  price or tax. Before, such a session failed
  at completion, because Spree refused the address PayPal's empty shipping
  block produced.
- An express session whose cart changed between downloads only and something
  to ship (an item that ships was added, or the last one removed) is refused
  before PayPal is asked to capture. The session fails with no failed payment
  recorded; at update it is refused and stays pending.
- Spree 6.1: a capture PayPal reports `DECLINED` or `FAILED` takes its failure
  kind from the card processor's response code, and records that code as the
  reason code:

  | Processor code | Failure kind |
  |---|---|
  | `5120` (insufficient funds) | `insufficient_funds` |
  | `5400` (expired card) | `expired_card` |
  | `5110`, `00N7` (CVV2 failure) | `incorrect_cvc` |
  | `1330` (invalid account) | `incorrect_number` |
  | `9520` (lost or stolen) | `lost_or_stolen` |
  | `9500` (suspected fraud) | `risk_rule` |
  | any other, or none | `declined` |

- Spree 6.1: a refusal with issue `CARD_EXPIRED` is recorded as
  `expired_card`.

### Changed

- Spree 6.1: a PayPal refusal whose issue code the gem doesn't know, or that
  has none, is recorded as `provider_error`, not `declined`. A storefront then
  shows a processing problem rather than telling the buyer their bank
  declined, when the cause is more likely the store's PayPal setup.
- CI also runs the newest Spree 6.0 (6.0.7).

## 6.1.1

### Fixed

- Spree 6.1: Capture in the dashboard no longer marks a pending PayPal
  payment failed. From 6.1, Spree fails the payment when a capture raises a
  `GatewayError` ([spree/spree@68e96fa](https://github.com/spree/spree/commit/68e96faa139a18b8b061d4671a40224583bcec26)),
  which undid the gem's return to pending. So a capture PayPal was still
  processing, could not be read, or had taken for another amount left a
  payment PayPal may still complete, or had captured, reading failed.
  `Gateway#capture` now raises `Spree::Core::AmbiguousGatewayError`, which
  Spree leaves alone. Nothing changes on Spree 6.0.
- Spree 6.1: a refund PayPal never confirmed (a server error, a timeout, an
  answer that can't be read) is no longer recorded as a refund PayPal
  refused. From 6.1 Spree keeps a refused refund as failed and publishes
  `refund.failed` ([spree/spree@62be2fd](https://github.com/spree/spree/commit/62be2fd1d9a709b5f8fe51c2be9646f5955c621d)),
  but PayPal may have issued this one. `Gateway#credit` now raises
  `Spree::Core::AmbiguousGatewayError` with the same "check PayPal before
  retrying" message, so the refund workflow discards the unrecorded refund
  as on 6.0. A refund PayPal refused is still a failure, which 6.1 keeps as
  a failed refund with PayPal's reason.
- Spree 6.1: storing a captured PayPal order sets the session's amount to
  the amount PayPal captured, which its payment already records. From 6.1
  settlement refunds a payment whose session asks for more than its cart
  still owes ([spree/spree#15435](https://github.com/spree/spree/pull/15435)),
  so a session whose amount changed before the gem refused such changes
  would have had PayPal's correct capture refunded.

### Changed

- Spree 6.1: a capture PayPal declines is kept as a failed payment, with
  PayPal's reason, its issue code, and a failure kind
  (`declined`, `action_required` or `provider_account_error`), so Spree's
  failed payments report counts it. A capture inside the PayPal order reported
  `DECLINED` or `FAILED` also records its capture id. A session failed for
  anything else, such as an amount no longer due or express details Spree
  refuses, records no payment: nothing was declined and no money moved. On
  Spree 6.0 a failed session still records nothing.
- A PayPal error that carries no message of PayPal's own now reads
  `HTTP <status>` in a refusal, not the SDK's `<APIException status_code: …>`
  string, which Spree 6.1 would show staff as the reason.
- Development: the Gemfile requires `rspec-rails >= 7`. `spree_dev_tools`
  leaves it unpinned, and since webmock 5.0 brought in diff-lcs 2.x a fresh
  resolve fell back to rspec-rails 1.3.4, which cannot run the suite.

### Documentation

- The README says what Spree 6.0.6 changes for canceling an order: a
  completed PayPal payment now stays completed, with any refund recorded
  against it, instead of being marked void
  ([spree/spree#15248](https://github.com/spree/spree/pull/15248)). The gem
  needed no change: `Gateway#can_void?` already returns false for a completed
  payment. The cancel spec now covers both behaviours.
- The README says what Spree 6.0.4 changes for PayPal's webhook. A
  `COMPLETED` event that arrives after the storefront's confirm call now places
  a cart that nothing else placed, and a failed settlement is retried (five
  times by Spree's job, then by the queue backend) instead of dropped
  ([spree/spree#15133](https://github.com/spree/spree/pull/15133)). Both known
  limitations still apply before 6.0.4.

## 6.1.0

### Added

- Express checkout. `create_payment_session` with
  `external_data: { express: true }` creates a PayPal order that collects the
  shipping address (`GET_FROM_FILE`), with shipping options built from the
  cart's delivery rates (the option id is the delivery method's prefixed id).
  Gift card and store credit count in the breakdown's discount; unpriced rates
  are left out; if the breakdown can't balance, the order carries the amount
  alone with no options. PayPal takes at most 10 options, so a cart with more
  rates offers the selected rate and the first 9 others, cheapest first.
- `complete_payment_session` on an uncaptured express order writes PayPal's
  shipping name and address (as ship and bill address), the payer's email (if
  the cart has none) and phone onto the cart, and re-selects the delivery the
  buyer chose in PayPal (or, when PayPal offered no choice, the delivery the
  cart had, if the address is still offered it), atomically under the cart's
  row lock and skipped when already applied. The amount check and capture
  follow. A refusal fails the session with nothing captured.

  If a store requires a phone number on addresses and the buyer's PayPal account
  has none, express completion fails after approval. Such stores should not
  require a phone number, or should keep express checkout off.
- The `client_id` preference is now public, so storefronts receive it with the
  payment method.
- A new `enable_express_checkout` preference (default on). It is exposed with
  the public preferences so a storefront can hide express checkout; the gem does
  not enforce it.

### Changed

- `update_payment_session` accepts an update on a pending express session: it
  PATCHes the PayPal order from the cart (amount replaced, shipping options
  added). It refuses a session that isn't pending, a cart with no delivery, and
  an amount the cart doesn't owe. Non-express sessions still refuse amount
  changes.

## 6.0.5

### Fixed

- The dashboard no longer offers **Void** on a completed PayPal payment. The
  payment is captured, so Void could only fail, telling the merchant to refund
  instead. `Gateway#can_void?` now returns false for a completed payment;
  Spree 6.0.2 and later ask it before showing Void. (Earlier Spree 6.0 releases
  go by the payment's status alone, so this changes nothing there.)

  A void requested through the API is now refused by Spree before it reaches
  the gateway, with Spree's `payment_not_voidable` error. Payments PayPal may
  still complete (checkout, pending, processing) are unchanged: Spree still
  asks the gateway, which refuses them, so canceling their order still stops
  and says PayPal is still processing the payment.

### Changed

- The test bundle requires `ostruct`. Spree's `stringex` requires it without
  depending on it, Ruby 4.0 no longer ships it as a default gem, and `oj`
  stopped pulling it in with 3.17.8, so the dummy app failed to boot.

## 6.0.4

### Added

- A setup guide for store staff, `docs/setup.md`: creating the PayPal app,
  working out the webhook address, which events to subscribe, where the
  Webhook ID goes, testing in the sandbox, and troubleshooting. The PayPal
  card's **Setup guide** link under Settings → Integrations now opens it
  instead of the README.
- `Gateway.description`, one line on what the provider does. The dashboard
  shows it on the PayPal card before PayPal is connected, and in the "add
  payment method" picker. A connected method's card still shows that record's
  own Description, which storefronts may show to buyers.

## 6.0.3

### Added

- A payment session's `external_data` carries `client_id`, the payment
  method's PayPal client id. A storefront that loads PayPal's JS SDK with it
  always uses the same PayPal app (sandbox or live) as the order. A client id
  set in storefront config at build time could point at the live app while the
  backend used the sandbox one, and checkout then failed. PayPal client ids are
  public: the SDK sends them in its script URL.

## 6.0.2

### Fixed

- The PayPal SDK no longer writes a `WARN Request …` and `WARN Response …` line
  to standard output for every PayPal call. Given no logger, the SDK printed to
  standard output at the level the gem passed, outside the app's log level and
  format. `Spree::PaypalMerchant::SdkLogger` now hands those lines to the Rails
  log at `debug`, prefixed `[spree-paypal_merchant]`, so a production log at
  `info` leaves them out (see "Logging" in the README).

## 6.0.1

To record refunds made in PayPal, subscribe the webhook to
`PAYMENT.CAPTURE.REFUNDED` (see "Refunds made in PayPal" in the README).

### Added

- Refunds made in PayPal's dashboard are recorded in Spree, so the order no
  longer shows as paid. `PAYMENT.CAPTURE.REFUNDED` queues
  `Spree::PaypalMerchant::SyncRefundsJob` for the payment it is about. The job
  reads the payment's refunds from PayPal, not from the event, and records each
  `COMPLETED` one Spree doesn't have: PayPal's amount, the PayPal refund id as
  the transaction id, and the store's refund reason. The order's payment state
  and totals update as for a refund made in Spree, and PayPal is never asked to
  refund it again.
  - Refunds made from Spree carry their PayPal refund id and are not recorded
    twice. While one is still waiting for PayPal's answer, the job tries again
    later.
  - The reason is the store's "Return processing" reason, or else its first by
    name. None is created: with no reason, nothing is recorded and a warning
    is logged.
  - A refund in another currency, or for more than is left to refund, is
    logged and not recorded.
  - Payments taken on 5.x are synced too.
- `spree:paypal_merchant:sync_refunds[<order number>]` records the refunds made
  in PayPal for one order, such as those made before the webhook was set up,
  and prints what it recorded or skipped.
- The payment method's card under Settings -> Integrations shows PayPal's mark
  and links to the README. The mark ships with the gem
  (`lib/spree/paypal_merchant/paypal-mark.svg`) and `Gateway.logo_url` serves
  it as a data URI, so the dashboard needs no asset pipeline and fetches it
  from no other host. The mark is PayPal's trademark, not covered by the gem's
  license.

### Fixed

- `Gateway#webhook_url` is an absolute URL, `https://` in production. It had no
  scheme, so PayPal would not take it. When the Spree API is on another host
  than the store's URL, give PayPal the API host (see the README).
- `PAYMENT.CAPTURE.REFUNDED` no longer maps to canceling the payment session.
  Its resource is the refund, which names no PayPal order, so the event was
  dropped; at most it could cancel a session still open, and a refund never
  cancels one.

## 6.0.0

Ports the gem to Spree 6. The major version tracks Spree's. Spree 5.6 stays
on 5.2.x, on the `5-2-stable` branch. To upgrade, see "Upgrading from 5.2" in
the README.

The storefront contract is unchanged. The Store API type is still
`paypal_merchant`, and the payment session's `external_data` and the payment
method's `public_preferences` keep their keys.

### Requirements

- Spree `~> 6.0` and Ruby 3.3 or newer.
- The `spree_admin` dependency is gone. Spree 6 has no Rails admin; its
  dashboard builds the settings form from the gateway's preferences.
- `faraday` (`~> 2.0`) and `net-http-persistent` (`~> 4.0`) are declared. The
  gem uses both directly; before, they came only through `paypal-server-sdk`.

### Checkout

- Sessions belong to the cart. The amount is the cart total less store
  credit and gift cards. A zero amount raises `Spree::Core::GatewayError`.
- A session's amount can't change once its PayPal order exists. Updating a
  session with a different amount raises `Spree::Core::GatewayError` (a 422
  from the Store API) telling the storefront to create a new session, and
  `external_data` sent by the client is not stored. The payment records the
  amount PayPal captured, not the session's. Before, a client could change the
  amount, and a cart with store credit could be placed as paid in full while
  PayPal took less and the store credit went unspent.
- A payment source Spree refuses no longer blocks settlement. Spree keeps a
  source's profile id unique per source type, not per payment method, so a
  PayPal account that already had a source under another PayPal method (a
  second store, a recreated method) made settlement fail after PayPal took
  the money, and every retry failed the same way. The payment now settles
  without a source, and the refusal is logged.
- The storefront's confirm call and PayPal's webhook settle through Spree 6's
  shared path, in either order, and produce one payment. A webhook that arrives
  first reads PayPal's order, creates the payment and completes the cart.
- Settlement reads the capture, not the order. PayPal can report an order as
  `COMPLETED` whose capture was declined, as can happen with Card Fields.

  | Capture status | Result |
  |---|---|
  | `COMPLETED` | A captured payment |
  | `PENDING` | A pending payment; the `COMPLETED` event completes it later |
  | `DECLINED`, `FAILED`, none | The session fails; no payment is created |

  5.2.0 treated a pending capture as paid.
- `PAYMENT.CAPTURE.PENDING` (an eCheck, say) leaves the Spree payment pending.
  `PAYMENT.CAPTURE.COMPLETED` completes it.
- A webhook settles only when PayPal's order shows the capture `COMPLETED`,
  `PENDING` or `PARTIALLY_REFUNDED`. If PayPal's order can't be read, or shows
  none of these, the event is dropped. Spree does not retry it and PayPal does not resend it. See the
  README.
- `CHECKOUT.ORDER.APPROVED` is ignored. An approved order holds no capture.
- A webhook for a checkout settled under 5.x is ignored, so it can't create a
  second payment.
- A session that can no longer be used is never captured. Confirming one that
  was canceled or failed, or whose cart is already a placed order, is refused.
  This stops a stale browser tab from paying twice.
- Creating a session cancels the cart's earlier open PayPal sessions. It
  raises if one of them is already completed.
- If a capture gets no clear answer from PayPal, the session stays open. A
  retry reads the order first, so a capture that went through is settled, not
  repeated.
- PayPal captures at checkout, whatever the store's default capture method is.
  A payment method whose own capture method is `on_dispatch` or `manual` is
  refused. The gateway's capture method is always `checkout`, so a store that
  defaults to `on_dispatch` or `manual` never captures a PayPal payment on
  dispatch, and never ships an unpaid PayPal order as one left for staff.
- Canceling a payment session is refused while PayPal's capture is `PENDING`,
  `COMPLETED` or `PARTIALLY_REFUNDED`, because money has moved or is on its
  way. Otherwise it cancels.
- The gateway customer profile is looked up by the owner's customer. An owner
  with no customer (a guest) gets none.

### Refunds and cancels

- A refund reads the capture id from the payment. A payment taken on 5.x
  refunds as before, through its response code.
- Refund amounts follow the currency's decimals, so a yen refund has none.
- When a refund's outcome is unknown (a timeout or connection error), the
  refund fails with a message telling the admin to check PayPal before
  retrying. PayPal may have issued it.
- A refund that PayPal reports as `FAILED` or `CANCELLED` fails. A `PENDING`
  refund is recorded.
- Canceling a completed payment refunds it through Spree's refund workflow,
  unless told to keep the money.
- Void and cancel refuse a payment PayPal may still complete (checkout,
  pending or processing state), with a "still processing" message. Capture
  settles it as PayPal did, or refund it once PayPal completes it.
- Capture in the dashboard reads PayPal and never captures again. A
  `COMPLETED` capture completes the payment, and a denied or declined one fails
  it. While PayPal is still processing the capture, or can't be read, Capture
  says so and leaves the payment pending, so it can be pressed again. It takes
  the whole payment only, since PayPal captured it all at checkout.
- Spree's checkout processing can't authorize or purchase with this gateway.
  It fails, saying PayPal payments are taken through a payment session.
  Before, it raised `ActiveModel::UnknownAttributeError`.
- Canceling an order with Spree's default (`refund_payments: false`) marks a
  completed PayPal payment void in Spree while PayPal keeps the money. Refund
  it before canceling, or refund it in PayPal.
- A failed, void or invalid payment cancels in Spree with no PayPal call.
- Void always fails. PayPal payments are captured at checkout, so there is
  nothing to void: refund the payment instead.

### Order payload

- Every discount counts, promotion and manual.
- A free-shipping discount goes in PayPal's `shipping_discount`.
- Fees go in `handling`.
- Amounts are rounded with Spree's currency rules, so a unit price with four
  decimals is sent with the currency's own.
- Line items are left out when they don't add up to the item total. The buyer
  sees no itemised list in PayPal for that order only. With two-decimal prices
  it never happens.
- When the breakdown can't balance, or has a negative figure, only the amount
  is sent.
- The breakdown still sends only `additional_tax_total`.

### Timeouts and retries

- Every Orders and Payments API request has a 15-second timeout. The
  gem's own webhook-verification and token requests time out after 5 seconds
  to connect and 10 to read.
- PayPal reads (GET) are retried up to 3 times. Only GET and PUT are
  retried, and the client says so explicitly.
- Creating, capturing and refunding are never re-sent automatically.
- A PayPal server error whose body isn't JSON (an HTML 502 page, say) is
  treated like a timeout: PayPal may have acted. A refund fails with the
  message to check PayPal before retrying, a confirm leaves the session open,
  and Capture leaves the payment pending. Before, the SDK's `TypeError`
  escaped, and the refund failed with a generic error.
- The webhook signature check treats more transient failures as a failed
  check: a reset connection, a TLS error, a broken HTTP exchange. Spree answers
  401 and PayPal sends the event again. The Card Fields token request handles
  the same failures by creating the session without a token.
- A PayPal error with no message of its own is reported with PayPal's issue
  descriptions.

### Payment sources

- The PayPal, Apple Pay and card sources store their fields in `metadata`
  (Spree 6 merged `private_metadata` into it). The accessors keep their names.
- A PayPal wallet with no PayPal account id is keyed by the cart's (or
  order's) prefixed id instead of the order number, so a 5.x source of that
  kind isn't reused.

### Removed

- The 5.x checkout flow: `Spree::PaypalMerchant::Order`, `CreatePayment`,
  `CaptureOrder`, the order's `paypal_id`, and the gateway's `find_order`. It
  had no routes. The gateway's `authorize`, `purchase` and `capture` are
  rewritten for Spree 6 (see "Refunds and cancels").
- The ERB admin views and the `*_partial_name` hooks.
- `Spree::PaypalMerchant::Base`, an abstract model class nothing inherits from
  any more.
- The `spree_paypal_merchant_orders` table stays, and no migration drops it in
  this release.

### Known limitations

- PayPal treats HUF and TWD as zero-decimal currencies, but Spree formats them
  with two decimals, so those currencies aren't supported.
- Multi-seller checkouts, where one payment covers several orders, aren't
  tested.
- A payment the storefront confirmed on a cart it never completed isn't
  placed by PayPal's later webhook. It has to be placed by hand.
- If the webhook settles first and completing the cart then fails, Spree rolls
  the payment back and the event is dropped. The storefront's confirm call
  settles it instead.

## 5.2.0

Renamed from `spree-paypal_platform`. Same code, new name.

| | Before | After |
|---|---|---|
| Gem | `spree-paypal_platform` | `spree-paypal_merchant` |
| Require | `spree/paypal_platform` | `spree/paypal_merchant` |
| Constant | `Spree::PaypalPlatform` | `Spree::PaypalMerchant` |
| Table | `spree_paypal_platform_orders` | `spree_paypal_merchant_orders` |
| Store API type | `paypal_platform` | `paypal_merchant` |
| Generator | `spree:paypal_platform:install` | `spree:paypal_merchant:install` |

To upgrade, swap the gem in the Gemfile and run
`bin/rails g spree:paypal_merchant:install`. It copies
`RenameSpreePaypalPlatformToPaypalMerchant`, which renames the table and
rewrites stored STI class names (payment methods, payment sources, payment
sessions). Map the `paypal_merchant` Store API type in the storefront
*before* deploying the backend.

Entries below use the old name.

## 5.1.5

- Gift cards and store credit: the PayPal order is created for the amount
  due (`total_minus_store_credits`), not the full order total. Before, PayPal
  charged the full total while Spree recorded the gift card as paying part
  of it, so the customer paid twice for that part. A partial charge is sent
  as a plain amount, without the breakdown and items that sum to the full
  total.
- Completing a session refuses to capture when the PayPal order amount no
  longer matches the amount due (e.g. a gift card was applied, or the cart
  changed, after the PayPal order was created). The session fails and the
  storefront creates a new one.

## 5.1.4

- `enable_card_fields` preference (checkbox, default on).
- Storefront sees `enable_apple_pay` and `enable_card_fields` on the payment
  method (`public_preferences`) and on the payment session `external_data`.
- Client token is not requested when Card Fields are disabled.

## 5.1.3

Remove the unused `apple_pay_domain` preference. Domain registration is
in the PayPal dashboard, not this field.

## 5.1.2

- Completing a session GETs the PayPal order first and skips capture when
  it is already `COMPLETED` (Apple Pay `confirmOrder`).
- `CreateSource` accepts an empty `payment_source.paypal` hash from the
  create-order echo so checkout can finish after PayPal has taken payment.

## 5.1.1

First release.

- `Spree::PaypalPlatform::Gateway` for Spree 5.6+
- PayPal wallet, Apple Pay, and Card Fields on one payment method
- Store API v3 payment sessions
- `SET_PROVIDED_ADDRESS` so the storefront owns shipping
- VAT-safe amount breakdown (`additional_tax_total` only)
- Official `paypal-server-sdk` `~> 2.3`
- One migration: create `spree_paypal_platform_orders`
