# Monthly subscriptions

Use `create-subscription` for the group and product, then `sync-subscription`
for their localized values, sales territories and prices. Skip the creation
step for an existing product. Both commands default to a dry run and accept
the same private JSON file. Use `--output json` for a [release plan](json-output.md).

## Configuration

This fictional example offers a regular one-month subscription in three
territories. Canada uses Apple's equivalent of the US price. Japan has an
explicit local price. The amounts must match actual Apple price points.

```json
{
  "appID": "1234567890",
  "groupReferenceName": "Access",
  "productID": "com.example.access.monthly",
  "name": "Monthly",
  "subscriptionPeriod": "ONE_MONTH",
  "planType": "UPFRONT",
  "groupLocalizations": {
    "en-US": { "name": "Access", "customAppName": "Example" }
  },
  "localizations": {
    "en-US": { "name": "Monthly", "description": "One month of access" }
  },
  "availability": {
    "territories": ["CAN", "JPN", "USA"],
    "availableInNewTerritories": false
  },
  "pricing": {
    "baseTerritory": "USA",
    "basePrice": "4.99",
    "overrides": { "JPN": "480" }
  }
}
```

The first six fields are required. The selected app must resolve to
`appID`. Group reference names must be unambiguous. Apogee searches every
group for the exact product ID and checks its group, internal name and period.
It never renames, moves or deletes a product. Use `ONE_MONTH` with
`UPFRONT`. Apple's `MONTHLY` payment plan has a 12-month commitment.
The product must report multiseat billing as disabled. If that evidence
is missing after creation, inspect the existing product before retrying.
The pricing workflow rejects volume price tiers.

- Omitted sections preserve existing settings. Specify each JSON key once.
  Unknown options and explicit nulls are rejected.
- Only listed locales are created or updated. Group names are shared with
  other products in that group. Omitting `customAppName` preserves it.
- `availability` specifies the **complete** nonempty UPFRONT territory set
  and a separate choice for future territories. Removing a territory requires
  `--allow-destructive`. App distribution settings remain independent.
- `pricing` uses all selected sales territories by default. Set
  `pricing.territories` to a nonempty subset for a partial price change.
  Omitted territories keep their prices. The plan lists omissions.
  Overrides use local decimal strings and apply only to the named territory.
  Apple provides the equivalent prices at planning time. Apogee does not
  automatically reprice subscriptions when exchange rates change.

## Preview, confirm and verify

For a new product, review the identity plan first. Creating a product
reserves its product ID. Apple needs the resulting resource ID to look up
the actual price points, so creation does not apply the other sections.

```sh
apogee create-subscription --app-id 1234567890 --config subscription.json
apogee create-subscription --app-id 1234567890 --config subscription.json \
  --apply --plan-token "$CREATE_TOKEN"
```

Use the token from that command's dry run only after checking the group and
product. Next, inspect all proposed settings and the impact in each territory.
Use the new token from this second dry run.

```sh
apogee sync-subscription --app-id 1234567890 --config subscription.json
apogee sync-subscription --app-id 1234567890 --config subscription.json \
  --apply --plan-token "$SYNC_TOKEN"
```

A changing apply requires a matching plan token. All checks run again
before writes. A plan with unsupported actions blocks the entire apply.
Resolve conflicts separately or narrow `pricing.territories` and review
a new plan. For the SwiftPM plugin, replace `apogee` with
`swift package plugin --allow-network-connections all apogee`.
In Swift, pass the JSON as `Data` to `ReleaseAutomation.createSubscription`
or `syncSubscription` with the same app lookup and execution options.

## Change an existing price

Replace the pricing section with a dated request such as the following.
Choose a future calendar date. Omit unrelated settings for price-only work.

```json
{
  "pricing": {
    "baseTerritory": "USA",
    "basePrice": "5.99",
    "effectiveDate": "2099-05-01",
    "preserveCurrentPrice": true,
    "territories": ["CAN", "USA"]
  }
}
```

- Initial prices omit the date and subscriber settings. Configure new
  territories separately from a dated change.
- For a price increase, existing subscribers must keep their current price.
  Apogee requires explicit preservation and checks Apple's
  `INCREASE_PRESERVABLE` preview. The preview POST does not save a change.
- A decrease also affects existing subscribers. To accept this, explicitly
  add `"allowDecreases": true` under `pricing`, review the new plan and
  add `--allow-destructive` when applying. Preservation applies only to increases.
- Dates are compared with the UTC calendar day. A price starting today
  blocks a different change during the transition. An identical scheduled
  change is skipped. Conflicting reservations are never intentionally replaced
  or cancelled.

See [Apple's subscription pricing guide](https://developer.apple.com/documentation/appstoreconnectapi/configuring-subscription-prices-across-territories)
and [price change rules](https://developer.apple.com/help/app-store-connect/manage-subscriptions/manage-pricing-for-auto-renewable-subscriptions/).

## Recovery

Writes are sequential. Avoid concurrent edits in App Store Connect or
other clients. The last read and each write are separate requests.
A timeout, cancellation or failed comparison can leave partial changes.
Run the relevant dry run again and review the remaining work before retrying.
Never delete a product to retry creation. Apogee reads the schedule again
before each price write and compares the selected territories after applying.
Unexpected or missing read-back data stops the operation.

The product's review state is reported separately. Check missing review
metadata in App Store Connect, test purchases and restores, and handle
review submission separately. Neither command submits or releases an app.
