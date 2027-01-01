# spree-paypal_merchant

PayPal Checkout for Spree 6, as a single payment method covering the PayPal
wallet, Apple Pay, and Card Fields.

Published gem: **`spree-paypal_merchant`**  
Require: **`spree/paypal_merchant`**  
Constant: **`Spree::PaypalMerchant`**

This is not the official `spree_paypal_checkout` gem. It started from that
extension (VAT `AMOUNT_MISMATCH` guard, storefront-owned address) and adds
Apple Pay as a funding source of the same gateway.

## Requirements

Spree 6 (`spree ~> 6.0`) and Ruby 3.3 or newer. Spree 5.6 uses the 5.2.x
releases, on the `5-2-stable` branch.

## What it is

- One `Spree::PaypalMerchant::Gateway` payment method.
- Checkout goes through Spree's **Store API v3 payment sessions**
  (`POST /api/v3/store/carts/:id/payment_sessions` → complete).
- The storefront owns the address. The gem pins it with
  `SET_PROVIDED_ADDRESS` so PayPal does not re-collect it. A name or address
  the buyer corrects after the card form opened is sent to PayPal just before
  the capture, so the storefront needs no new session for it. If PayPal doesn't
  take the change, the gem logs a warning and takes the payment. This covers
  card payments: a PayPal wallet order keeps the address the buyer approved in
  PayPal, so create a new session when the address changes before that.
- The payment session's `external_data.client_id` is the client id to load
  PayPal's JS SDK with. It comes from the payment method, so the SDK always
  belongs to the same PayPal app (sandbox or live) as the order, and one
  storefront build can serve a sandbox and a live backend.
- PayPal **captures at checkout**, whatever capture method the store defaults
  to. Authorize now, capture later is not supported: a payment method whose own
  capture method is `on_dispatch` or `manual` is refused. Spree never captures a
  PayPal payment on dispatch, and never treats one as left for staff to collect.
- A payment session's amount is fixed once its PayPal order exists. Changing
  it is refused: the storefront creates a new session instead. The payment
  records the amount PayPal captured.
- The storefront's confirm call and PayPal's webhook settle through the same
  Spree path, in either order. Whichever arrives first creates the payment, and
  the other never creates a second one. On Spree 6.0.4 and later, a webhook
  that arrives second still places the cart if nothing has placed it yet.
- Amount breakdown sends **only `additional_tax_total`**. Sending full
  `tax_total` double-counts included VAT and trips PayPal `AMOUNT_MISMATCH`.
- Talks to PayPal via the official
  [`paypal-server-sdk`](https://github.com/paypal/PayPal-Ruby-Server-SDK) gem
  (`~> 2.3`).

Apple Pay is not a second payment method and not a Spree Integration. It is
a `payment_source.apple_pay` on the same Checkout order.

## Installation

```ruby
gem 'spree-paypal_merchant'
```

```bash
bundle install
bin/rails g spree:paypal_merchant:install
```

The generator copies the migrations. Pass `--auto-run-migrations` to skip the
prompt.

Then connect PayPal in the dashboard under **Settings → Integrations**. The
**[setup guide](docs/setup.md)** walks store staff through it: the PayPal app,
the webhook address and events, and testing in the sandbox. The card's
**Setup guide** link opens it too. The preferences it sets:

| Preference | Purpose |
|---|---|
| `client_id` / `secret_key` | REST app credentials from the PayPal Developer Dashboard. `client_id` is public and sent to storefronts with the payment method; `secret_key` never is. Before 6.6.0 it was `client_secret` |
| `webhook_id` | The ID PayPal gives the webhook, which the gem checks each call against. Before 6.6.0 it was `webhook_secret` |
| `test_mode` | Sandbox vs live |
| `enable_apple_pay` | Offer Apple Pay on the storefront (default on) |
| `enable_card_fields` | Offer Card Fields on the storefront (default on) |
| `always_request_3d_secure` | Have the buyer's bank confirm every card (default off). See [3-D Secure](#3-d-secure) |
| `store_name_on_statements` | Put the store's name on card statements instead of the PayPal account's (default off). See [The name on card statements](#the-name-on-card-statements) |
| `enable_express_checkout` | Offer PayPal express checkout (PayPal's button on the cart) on the storefront (default on). A storefront switch only: the gem exposes it but does not enforce it |

Webhook URL is the standard Spree v3 payments webhook. PayPal only accepts an
absolute `https://` URL:

```text
https://<store>/api/v3/webhooks/payments/<prefixed-payment-method-id>
```

The gateway's `webhook_url` builds it from the store's URL. When the Spree API
is served from another host than the store's URL (a headless storefront on its
own domain, say), give PayPal the **API host** instead:

```text
https://<api host>/api/v3/webhooks/payments/<prefixed-payment-method-id>
```

Subscribe it to these events. Others, such as `CHECKOUT.ORDER.APPROVED`, are
ignored.

| Event | What the gem does |
|---|---|
| `PAYMENT.CAPTURE.COMPLETED` | Settles the payment as captured |
| `PAYMENT.CAPTURE.PENDING` | Settles it as pending (an eCheck, say); `COMPLETED` completes it later |
| `PAYMENT.CAPTURE.DENIED`, `PAYMENT.CAPTURE.DECLINED` | Fails the payment session if it is still open. A payment already left pending by `PAYMENT.CAPTURE.PENDING` stays pending (no money was taken); use Capture in the dashboard: it reads PayPal and fails the payment if PayPal denied the capture (or completes it if PayPal completed it) |
| `PAYMENT.CAPTURE.REFUNDED` | Records the refund on the Spree payment (see [Refunds made in PayPal](#refunds-made-in-paypal)). PayPal sends it for refunds made from Spree too; those are not recorded twice |
| `PAYMENT.CAPTURE.REVERSED` | Cancels the payment session if it is still open and the event names the PayPal order. The event leaves a completed session and its payment as they are. But the refund sync records whatever PayPal lists as a `COMPLETED` refund of the capture, so if PayPal lists a reversal (after a chargeback, say) among the order's refunds, a later sync records it as a refund |

## In the dashboard

- **Capture** on a pending PayPal payment reads PayPal and settles the payment
  the way PayPal did. It completes the payment if PayPal completed the capture,
  and fails it if PayPal denied or declined it. It never captures again. While
  PayPal is still processing the capture, or can't be reached, Capture says so
  and the payment stays pending, so Capture can be pressed again. Capture takes
  the whole payment: PayPal captured it all at checkout.
- **Failed payments** (Spree 6.1 and later). A capture PayPal declines at
  checkout is kept on the cart as a failed payment, with PayPal's reason and
  issue code, so Spree's failed payments report counts it. A session that
  fails for another reason (the amount due changed, or Spree refused the
  express checkout details) leaves no payment. Before 6.1 no failed payment is
  recorded. Each failed payment carries Spree's failure kind, which a
  storefront turns into a message for the buyer:

  | PayPal says | Failure kind |
  |---|---|
  | Capture `DECLINED`/`FAILED`, card processor code `5120` | `insufficient_funds` |
  | … code `5400` | `expired_card` |
  | … code `5110` or `00N7` | `incorrect_cvc` |
  | … code `1330` | `incorrect_number` |
  | … code `9520` | `lost_or_stolen` |
  | … code `9500` | `risk_rule` |
  | … any other code, or none | `declined` |
  | Refusal `CARD_EXPIRED` | `expired_card` |
  | Refusal `INSTRUMENT_DECLINED`, `TRANSACTION_REFUSED`, `PAYER_CANNOT_PAY` | `declined` |
  | Refusal `PAYER_ACTION_REQUIRED` | `action_required` |
  | 3-D Secure check failed or rejected | `authentication_failed` |
  | 3-D Secure check not finished, or its result unknown | `authentication_required` |
  | Refusal `PAYEE_*` | `provider_account_error` |
  | Any other refusal, or one with no issue code | `provider_error` |

  The processor codes are as PayPal names them (`PaypalServerSdk::ProcessorResponseCode`). The
  failed payment's reason code is the processor code when there is one, else
  the capture status or PayPal's issue code. For a 3-D Secure check it is
  `3DS_` and PayPal's authentication status, such as `3DS_N`.
- **Canceling an order** with Spree's default (`refund_payments: false`) keeps
  the money at PayPal. Refund the payment in the dashboard before canceling the
  order, or refund it in PayPal. From Spree 6.0.6 a canceled order's completed
  PayPal payment stays completed, with any refund recorded against it
  ([spree/spree#15248](https://github.com/spree/spree/pull/15248)); before
  6.0.6 Spree marked it void, even while PayPal still held the money.
- **Void** always fails. A PayPal payment holds captured money, so refund it
  instead. On Spree 6.0.2 and later the dashboard doesn't offer Void on a
  completed PayPal payment at all. One that PayPal is still processing can't be
  voided or canceled; refund it once PayPal completes it.

## Refunds made in PayPal

A refund made in PayPal's own dashboard is recorded in Spree, so the order
stops showing as paid. When PayPal sends `PAYMENT.CAPTURE.REFUNDED`, the gem
queues `Spree::PaypalMerchant::SyncRefundsJob` (on Spree's payment webhook
queue, 30 seconds later) for the payment the refund is about. The job reads the
payment's refunds from PayPal, not from the event, and records each `COMPLETED`
one Spree doesn't have yet:

- as a Spree refund for PayPal's amount, with the PayPal refund id as its
  transaction id, so Spree never asks PayPal to refund it again. Its metadata
  says it was recorded from PayPal. The order's payment state and totals update
  as for a refund made in Spree.
- with the store's **Return processing** refund reason, the one Spree's refund
  workflow defaults to, or else the store's first reason by name, as the admin
  API defaults. The gem never creates a reason: with none, nothing is recorded
  and a warning is logged.

Refunds made from Spree already carry their PayPal refund id, so they are never
recorded twice, and the job runs again later while one is still waiting for
PayPal's answer. Not recorded, and logged: a refund PayPal hasn't completed, one
in another currency than the payment's, one for more than is left to refund,
and any refund of a payment that isn't completed (one Spree voided, say).
Payments taken on 5.x are synced too.

The sync records whatever PayPal lists as a `COMPLETED` refund of the
payment's capture. If PayPal lists a reversal there (after a chargeback, say),
the sync records it as a refund, though `PAYMENT.CAPTURE.REVERSED` itself
changes nothing.

Refunds recorded from PayPal don't run Spree's refund workflow, so its
callbacks (`:validate`, `:before_refund`, `:after_refund`) don't run for them.
App hooks registered there, such as a customer refund email, won't fire. The
`refund.created` and `payment.refunded` events do.

For refunds made before the webhook was set up, or ones the job gave up on,
run the same sync for one order's PayPal payments. It prints what it recorded
or skipped, and running it again records nothing new:

```bash
bin/rails 'spree:paypal_merchant:sync_refunds[R123456789]'
```

## 3-D Secure

3-D Secure is the step where the buyer's bank asks them to confirm a card
payment. PayPal's Card Fields show it over the checkout, so the storefront has
nothing to build.

- **A failed check is never charged.** PayPal reports the result and would
  still capture, at the store's risk. Before it captures a card payment, the
  gem follows [PayPal's recommended
  actions](https://developer.paypal.com/docs/checkout/advanced/customize/3d-secure/response-parameters/):
  a check the buyer failed, the bank rejected, or nobody finished fails the
  payment session, like any declined card. A payment goes on when the check
  passed, when PayPal made none, and when none was possible (the bank takes no
  part, or its system was down) and PayPal says to continue.
- **When PayPal asks.** By default PayPal asks only where the law requires it,
  such as for PSD2. Turn on `always_request_3d_secure` to ask for every card.
  That usually moves the loss from a fraudulent payment to the bank, but some
  buyers give up at the extra step.
- **With the setting on, a normal session is for cards.** PayPal takes the
  request on the card, so the session's PayPal order is made for one. Whether
  the PayPal wallet or Apple Pay can pay for such an order is untested: try
  them in the sandbox first if your storefront offers them on a normal session.
  The setting doesn't reach [express sessions](#express-checkout), whose orders
  are made for the PayPal wallet. A failed check is refused there too.

## The name on card statements

By default PayPal puts the name set in the PayPal account on the buyer's card
statement. Stores that share one account then all show the same name, which
their buyers may not recognise. Turn on `store_name_on_statements` to send the
Spree store's name with each payment instead.

- **Cards and Apple Pay** show the store's name alone, up to 22 characters.
- **Payments from a PayPal account** start with PayPal's own prefix and the
  account's name, and all of it has to fit in 22 characters. The store's name
  gets what is left, which may be nothing. Shorten the account's name in PayPal
  to make room.
- PayPal shows the name in capitals and supports letters, digits, spaces,
  periods and dashes. The gem drops accents and leaves out anything else. A name
  with no such letter or digit isn't sent, and PayPal uses the account's.

## Apple Pay

1. Enable Apple Pay on the PayPal business account.
2. Register every storefront domain (and subdomain) that will show the button
   in the [PayPal Apple Pay domain
   registration](https://developer.paypal.com/docs/checkout/apm/apple-pay/)
   dashboard.
3. Headless storefronts load the PayPal JS SDK with `components=applepay`
   and render Apple's `ApplePaySession`. The gem records
   `payment_source.apple_pay` as
   `Spree::PaypalMerchant::PaymentSources::ApplePay`.
4. Safari + HTTPS only.

## Express checkout

Express checkout lets a buyer pay from the cart: PayPal collects the shipping
address and delivery choice, and the gem copies them onto the cart.

- **Create.** `create_payment_session` with `external_data: { express: true }`
  creates a PayPal order with `shipping_preference: GET_FROM_FILE`, so PayPal
  asks for the address. Shipping options are built from the cart's delivery
  rates; each option's id is the Spree delivery method's prefixed id. Gift card
  and store credit amounts count as a discount in PayPal's breakdown. Rates
  without a price are left out. PayPal takes at most 10 options, so a cart with
  more rates offers the selected rate and the first 9 others, cheapest first.
  If the breakdown can't balance, the order is created with the amount alone
  and no shipping options.
- **Update.** `update_payment_session` on a pending express session PATCHes the
  PayPal order from the cart: the amount is replaced and the shipping options
  are added. It refuses a session that isn't pending, a cart with no delivery,
  and an amount the cart doesn't owe. Sessions that aren't express still refuse
  amount changes.
- **Complete.** `complete_payment_session` on an express order PayPal hasn't
  captured writes PayPal's shipping name and address (as both ship and bill
  address), the payer's email (only if the cart has none) and phone onto the
  cart, and selects the delivery the buyer chose in PayPal. When PayPal offered
  no choice, the delivery the cart had is selected again, if the address is
  still offered it; otherwise Spree's default stays and the amount check
  decides. This happens atomically under the cart's row lock and is skipped if
  already applied. The existing amount check and the capture follow. If any
  step refuses, the session fails and nothing is captured.
- **Download-only carts.** When every item in the cart is a download
  (`cart.digital?`), the express session tells PayPal there is nothing to
  ship (`NO_SHIPPING`): PayPal asks for no address and offers no delivery, and
  the session keeps `shipping: false`. An update sends the amount alone.
  Completing it writes only an email, and only if the cart has none: a
  signed-in customer's own (where their downloads go), else the PayPal
  payer's. No address is written, not even the customer's saved ones, and
  nothing that changes the cart's price or tax. A session
  whose cart changed in between (an item that ships was added, or the last
  one removed) is refused before PayPal is asked to capture. Tax is the
  store's to settle: Spree taxes a cart with no shipping address at the
  market's own country, so a store that taxes by billing address must save
  the billing address before it creates the express session.
- **Switch.** `enable_express_checkout` (default on) is exposed with the other
  public preferences so a storefront can hide the button. The gem does not
  enforce it.

If your store requires a phone number on addresses and the buyer's PayPal
account has none, express completion fails after the buyer has approved the
payment. Such stores should not require a phone number, or should keep express
checkout off.

## Upgrading from 5.2

Bump the gem to `~> 6.0` as part of your Spree 6 upgrade.

- **No data migration of the gem's own.** Payment methods, sources and
  sessions keep their types. Spree's migrations move the sources' metadata.
- **The webhook URL is unchanged.** `CHECKOUT.ORDER.APPROVED` is no longer
  needed; the gem ignores it.
- **PayPal captures at checkout, whatever the store default is.** A store whose
  default capture method is `on_dispatch` still captures PayPal at checkout. Only
  a PayPal payment method whose own capture method is `on_dispatch` or `manual`
  is refused.
- **Old payments refund as before.** A payment taken on 5.x refunds through the
  capture id stored on it.
- **The storefront contract is the same.** The Store API type,
  `external_data` keys and `public_preferences` are unchanged. One thing is
  refused: a session's amount can't be changed after it is created, so a
  storefront that updated it must create a new payment session instead.
- **The 5.x checkout flow is gone.** `Spree::PaypalMerchant::Order`,
  `CreatePayment`, `CaptureOrder`, the order's `paypal_id` and the gateway's
  `find_order` are removed, along with the ERB admin views. Spree 6 has no Rails
  admin; its dashboard builds the settings form from the gateway's preferences.
  The `spree_paypal_merchant_orders` table stays. The gateway's `authorize` and
  `purchase` now fail, since PayPal payments are taken through a payment
  session, and `capture` reads PayPal (see "In the dashboard").

Three things to know before you cut over:

1. **Webhooks are one-shot before Spree 6.0.4.** Spree 6 settles a payment
   webhook in a background job. PayPal does not send it again, because Spree
   already answered 200. If the gem cannot read PayPal's order, or the order
   shows no completed, pending or partly refunded capture, settling fails.
   Before 6.0.4 that event is dropped at once. From 6.0.4, Spree's job retries
   it five times with backoff and then raises, so the queue backend's own
   retries apply too (Sidekiq's default is 25 more over about three weeks). A
   capture PayPal declined is then read, and reported as an error, on every
   attempt. The storefront's confirm step, or a later PayPal event, settles the
   payment instead.
2. **Check PayPal for captures still pending** (an eCheck, say). Under 5.x a
   pending capture was recorded as a completed payment. After the upgrade the
   gem ignores later PayPal events for checkouts settled under 5.x, so if
   PayPal denies or reverses one of those captures, Spree won't change. Handle
   any that fail by hand.
3. **A source's profile id can change.** A PayPal wallet with no PayPal account
   id is now keyed by the cart's (or order's) prefixed id instead of the order
   number. Such a source isn't reused, and a new one is created.

## Switching from Spree's PayPal gem

To replace Spree's own PayPal gem (`spree_paypal_checkout`) with this one:

1. In the Gemfile, remove `spree_paypal_checkout` and add `spree-paypal_merchant`.
2. Run `bundle install`.
3. Run `bin/rails g spree:paypal_merchant:install`, which copies this gem's migrations.
4. Run `bin/rails db:migrate`.

The migration `ConvertSpreePaypalCheckoutToPaypalMerchant` moves the old
gem's rows over to this gem, so the shop keeps its PayPal setup:

- **The PayPal payment method** becomes this gem's gateway, with the same id.
  Deleted ones are converted too. Spree loads every method in a store's list,
  deleted ones included, to add a new one, so a leftover old row would stop
  the store adding any payment method.
- **The keys and test mode** carry over. Spree's gem keeps the client ID among
  the secret settings; it is copied to where this gem reads it.
- **The webhook** Spree's gem registered becomes this gem's `webhook_id`.
  Its URL includes the payment method's id, which doesn't change, so PayPal
  keeps sending to it. Spree's gem didn't subscribe it to
  `PAYMENT.CAPTURE.REFUNDED` or `PAYMENT.CAPTURE.REVERSED`, and this gem
  registers no webhook of its own. Add both events to the webhook in PayPal,
  or refunds made in PayPal won't reach Spree (see the events under
  [Installation](#installation)).
- **Payment sources and payment sessions** become this gem's.
- **Payments are not changed.** Rows are chosen by the old class names only,
  so nothing already on this gem's classes is touched, and nothing is deleted.

The migration stops, changing nothing, if Spree's gem is still installed
(remove it first), or if it can't read that gem's secret settings (run it with
the app's Active Record encryption keys). Rolling back leaves the rows on this
gem's classes: putting them back would also catch the shop's own rows.

Before you switch, capture or void any PayPal payment that is only
authorized. Spree's gem can hold a payment without taking it, but this gem
takes PayPal payments at checkout: it can't capture or void an authorization
afterwards.

Past captured payments refund through this gem. It reads the capture id Spree's gem
recorded on the payment (`metadata['paypal_capture_id']`). For a payment from
that gem's 5.x days, which kept the capture id as its response code, it reads
the response code.

Card Fields and Apple Pay are on by default here, and Spree's gem has
neither. Turn `enable_card_fields` and `enable_apple_pay` off if another
method already takes cards.

## Logging

The PayPal SDK logs one line per request and one per response: the method, URL,
status and content type, never bodies or headers. The gem sends these lines to
the Rails log at `debug`, prefixed `[spree-paypal_merchant]`, so a production
log at `info` leaves them out. To see them, set the log level to `debug`.

## Known limitations

- PayPal treats HUF and TWD as zero-decimal currencies, but Spree formats them
  with two decimals, so those currencies aren't supported.
- Multi-seller checkouts, where one payment covers several orders, aren't
  tested.
- **Before Spree 6.0.4:** if the storefront confirms the payment but never
  completes the cart (the buyer closes the tab between the two calls), PayPal's
  later `COMPLETED` event doesn't place the cart. Spree's webhook placed a cart
  only when it was what settled the payment, so the payment sits on an unplaced
  cart and the order has to be placed by hand. Spree 6.0.4 places the cart from
  that event ([spree/spree#15133](https://github.com/spree/spree/pull/15133)).
- If the webhook settles first and completing the cart then fails (stock, a
  validation, tax), Spree rolls the payment back with it. Before Spree 6.0.4 the
  one-shot event is then dropped. From 6.0.4 it is retried: five times by
  Spree's job, then by the queue backend (see "Webhooks are one-shot before
  Spree 6.0.4" above). That recovers a passing failure such as a lock timeout.
  A lasting one, such as stock, keeps failing until the retries run out, and a
  late retry can place the cart once the cause is gone. Either way, the
  storefront's confirm call settles the payment instead.
- **From Spree 6.1** Spree returns a payment its cart doesn't owe, or whose cart
  can't be completed, instead of leaving the money captured
  ([spree/spree#15435](https://github.com/spree/spree/pull/15435)). A PayPal
  payment is refunded through this gem with the reason "Payment Not Applied",
  and the buyer can pay again. If PayPal doesn't confirm that refund (a server
  error or a timeout), nothing is recorded and the webhook job tries the return
  again, up to five times, then reports the error. The retry is for the whole
  capture, so if the first refund went through, PayPal refuses the second.

## Developing

```bash
bundle install
bundle exec rake test_app
bundle exec rspec
```

Specs run against PostgreSQL (set `DATABASE_URL`). To test one Spree version,
set `SPREE_VERSION`, for example `SPREE_VERSION=6.0.0 bundle update spree`. CI
runs Spree 6.0.0, 6.0.7 (the newest 6.0) and the newest release, each on Ruby
3.3 and 4.0.

## License

MIT. Derived from [spree/spree_paypal_checkout](https://github.com/spree/spree_paypal_checkout)
(Vendo Connect Inc.), re-namespaced and extended by Aypex.

The PayPal mark (`lib/spree/paypal_merchant/paypal-mark.svg`) is PayPal's
trademark, included only to identify the payment method in the Spree
dashboard, and is not covered by this gem's license.
