# Lift ERP for CoCoCo

A [CoCoCo](https://wearecococo.com) module that syncs a [Lift ERP](https://lifterp.com)
installation into CoCoCo, one way (Lift → CoCoCo):

- **customers** and their **contacts**;
- **orders**, as CoCoCo orders, order lines, jobs, components and operations;
- **production progress** from Lift's production dashboard, as operation status
  and quantities.

It only ever reads from Lift: every request is an HTTP `GET`.

The module owns everything the integration needs:
- the integration and its published release;
- a network, and an HTTP device pointing at your Lift API;
- the service account the integration runs as, with its IAM policy;
- the installed integration instance.

## Quick start

Add the module to your stack:

```hcl
variable "lift_url" {}
variable "lift_username" {}
variable "integration_bot_email" {}

module "lift" {
  source = "github:cococo-integrations/lift-erp"
  ref    = "v0.1.16"
  inputs = {
    lift_url  = var.lift_url        # e.g. https://<tenant>.lifterp.com/ords/api/<instance>/erp
    username  = var.lift_username
    bot_email = var.integration_bot_email
  }
}
```

Then lock the module, check and apply:

```sh
cococo modules install .          # downloads and locks the module; commit cococo.modules.lock.json
cococo check .
cococo plan .
cococo apply .
```

Then:

1. **Set the Lift password** on the integration instance. It's a write-only
   secret: set it in CoCoCo after the instance exists. Never put it in
   configuration or a variables file.
2. **Run the syncs**, in this order: `sync_customers`, then `sync_orders`,
   then `sync_progress` (see [Running the syncs](#running-the-syncs)).
3. **Turn on schedules** once the first runs look right (see [Inputs](#inputs)).

To upgrade, change `ref` to a newer tag, run `cococo modules update .`, and
review the plan. The instance always runs the release the module publishes, so
applying an upgrade upgrades the instance.

## Inputs

| Input | Required | Default | Description |
| --- | --- | --- | --- |
| `lift_url` | yes | | Base URL of the Lift REST API, ending in `/erp`. |
| `username` | yes | | Lift API username (HTTP Basic). The password is set on the instance. |
| `bot_email` | yes | | Email of the service account the integration runs as. |
| `instance_name` | | `Lift ERP` | Name of the integration instance. |
| `network_name` | | `Lift ERP` | Name of the network that groups the Lift device. |
| `device_identifier` | | `lift-erp-api` | Unique identifier of the Lift device. Changing it replaces the device. |
| `schedule_customers` | | `false` | Sync customers (with contacts) every 5 minutes. |
| `schedule_contacts` | | `false` | Sweep all contacts every 30 minutes. |
| `schedule_orders` | | `false` | Sync orders every 5 minutes. |
| `schedule_progress` | | `false` | Follow the production dashboard every 5 minutes. |
| `mapping` | | `""` | JSON overrides for your installation; see [Mapping](#mapping). |

**Outputs:** `integration_id`, `definition_id`, `device_id`, `network_id`,
`instance_id`, `service_account_id`.

## Running the syncs

Each sync is an integration Action. Run them from CoCoCo, or with the bundled
[CLI plugin](#cli-plugin). Each run does a bounded amount of work (about 45
seconds) and stores its progress, so repeated runs walk through everything.

| Action | What it does |
| --- | --- |
| `sync_customers` | Customers changed since the last run, each with its contacts. The first runs walk the whole customer list. |
| `sync_contacts` | Refreshes contacts for the next page of customers; repeated runs cover every customer. |
| `sync_orders` | Orders changed since the last run, 25 a run. Retries earlier failures first. |
| `sync_order` | One order by Lift order number (`{"orderNumber": "…"}`), written even if unchanged. |
| `sync_progress` | Sweeps the production dashboard and re-syncs orders whose lots moved. |
| `sync_status` | Stored progress of each sync. Doesn't contact Lift. |
| `reset_sync` | Forgets one sync's progress, so it starts again from the beginning. |
| `lift_get` | Inspection only: `GET` any Lift path and return the status and body as sent. |

Customers come first: an order whose customer isn't in CoCoCo yet is kept for
retry rather than written.

### Knowing when you're up to date

Each `sync_orders` run ends with one log line, also returned as the Action's
result:

```
orders fetched=25 written=25 unchanged=0 jobs=203 operations=410 retry=0 cursor=nil
  progress 173/2526 (6.8%) · 9.8s total · lift 4 calls 3900ms (…) · cococo 130 calls 5200ms (…) · processing 700ms
```

- `progress done/total` shows the walk through the current window of orders.
  The first window is every order in Lift.
- `up to date` replaces it once the window is finished. After that, each run
  reads only orders changed since then. Lift filters by whole days, so a run
  never fetches zero orders: `written=0` with everything `unchanged` means
  nothing has changed.
- `retry` counts orders waiting to be retried. Usually their customer isn't
  synced yet.
- The timing splits each run between waiting on Lift (per endpoint), waiting
  on CoCoCo, and the integration's own processing.

`sync_status` (or `cococo lift sync-status`) shows the same from stored state.
The order sync is caught up when it has a `cursor` and no `offset`.

## How Lift maps to CoCoCo

**Customers and contacts.**
- CoCoCo's `externalId` is Lift's `customerId` / `contactId`.
- A customer's email is Lift's default invoice address, when that holds an
  email address. Credit limit and credit hold are carried over.
- A contact's email and phone come from its contact methods: email, then
  office, mobile and home phone.
- These are skipped:
  - contacts without both a first and a last name;
  - inactive contacts CoCoCo doesn't already have.

**Orders.**
- **A job is one produced thing**: one Lift order line.
  - Its **component** (`<orderLineId>:main`) is that line's physical piece.
  - Its **operations** are the line's routed Lift steps
    (`<orderLineId>:<stepId>`). Steps with no operation kind (proofing,
    approval, ship, invoice, completed) aren't operations.
- **Kits** (lines `N`, `N.01`, `N.02`, …):
  - By default a kit becomes a **job group** of its children's jobs. The
    parent line is a job too only when Lift routes it.
  - A kit configured as `assembly` (for example a book) is instead one job,
    whose children are its components.
- **Order lines** are numbered Lift line × 100 (1 → 100, 1.01 → 101) and point
  at their job.
- **Lines that don't become jobs:**
  - lines with quantity 0 become neither a job nor an order line;
  - child lines whose parent line isn't on the order, and lines nested deeper
    than `N.NN`, become order lines without a job, with a warning in the log.
- **Status:**
  - Job status follows the line's Lift step. A line status of `-1` gives
    `CANCELLED`, and a step with no mapping gives `EXCEPTION`.
  - Order status follows the header's step, with `PARTIALLY_SHIPPED` derived
    from the lines.
- **Dashboard lots** aren't CoCoCo objects. They set operation status and
  quantities (`metadata.qtyAtStep`, `qtyDone`, `lots`):
  - `RUNNING` when a lot at the step has its timer started;
  - `AVAILABLE` when lots wait there;
  - `COMPLETED` once the whole quantity has moved past.

**Not handled yet:** shipments, Lift's schedule, Lift production jobs
(batches), customer addresses and active status, and anything written back to
Lift.

## Mapping

Lift installations are configured differently: steps, statuses, line
attributes and kits vary. The built-in defaults come from a reference
installation. The `mapping` input takes a JSON object merged over them:

```json
{
  "statusCodes":    { "IN_DESIGN": "PREPRESS" },
  "stepStatus":     { "1005": "PRESS", "CREATE_SCREEN": "PREPRESS" },
  "operationKinds": { "PRINT": "DIGITAL_PRINTING", "PROOF": "CUSTOM" },
  "dimensions":     { "width": "Width (in)", "height": "Height (in)", "unit": "IN" },
  "productCodeLabel": "Product Code",
  "kitMode":        "group",
  "kitModes":       { "Hardcover Book": "assembly" },
  "componentKinds": { "Book Cover": "COVER", "Book Pages": "TEXT" },
  "kitParentJob":   "if_routed",
  "currency":       "USD"
}
```

| Key | Meaning |
| --- | --- |
| `statusCodes` | Lift order-status code → CoCoCo job status. |
| `stepStatus` | Lift step (by `stepNameCode`, or by `stepId`, which wins) → CoCoCo job status. |
| `operationKinds` | Lift step → CoCoCo operation kind. Steps without a kind aren't operations. |
| `dimensions` | Labels of the line attributes holding width and height, and their unit. |
| `productCodeLabel` | Label of the line flex field holding a product code, if any. |
| `kitMode` / `kitModes` | `group` or `assembly`, by default and per kit product. |
| `componentKinds` | Kit child product → component kind, for assembly kits. |
| `kitParentJob` | Whether a group kit's parent line is a job: `if_routed` (default), `always` or `never`. |
| `currency` | Currency code for orders; leave it out for the platform default. |

Line attributes are matched by their Lift label, not their slot. A changed
mapping re-writes each order the next time it's read.

## Credentials and network access

- The device carries no authentication. The instance configuration holds
  `username`; the password is a write-only secret on the instance.
- Both are sent as HTTP Basic credentials on every request.
- The platform must be able to reach `lift_url`.

## CLI plugin

The module bundles a `lift` plugin for the `cococo` CLI. Review
`plugins/lift`, then approve it once in your project:

```sh
cococo plugin approve lift
```

```sh
cococo lift instances                     # the Lift ERP instances in this environment
cococo lift status
cococo lift sync-status
cococo lift sync-customers 5              # optional batch size
cococo lift sync-contacts
cococo lift run sync_orders
cococo lift run sync_order '{"orderNumber":"D0001234"}'
cococo lift get /api/v1/order-management/steps
cococo lift get /api/v1/order-management/order-headers '{"fetchSize":1}'
cococo lift reset-sync sync_orders
```

Each command takes an optional instance ID (`igi_…`) first. Without one, the
single Lift ERP instance in the selected environment is used. `get` is
read-only.

## Development

```sh
cococo test --environment prod .            # offline Lua test suites
cococo check --environment prod --offline . # configuration checks against validation/
```

Offline checks skip the platform's integration compiler, which type-checks the
Lua. Run `cococo check` from a consuming stack with a platform endpoint to run
it too.

`validation/` holds the CoCoCo platform schema the offline checks use.

### Releases

Published integration releases are immutable. To change the integration:

1. Copy the newest `releases/v…` directory, and bump `version` in its
   `main.cococo`.
2. Add it to `main.cococo`:
   - append its label to `history.releases`;
   - add a `module` and `integration_definition` pair for it;
   - point `publishedVersionId`, the instance's `definitionId` and the
     `definition_id` output at it.
3. Tag the commit `v<version>`.

Release labels are never removed from `history.releases`: installed stacks
record that history and refuse a list that loses or reorders labels. Older
releases can be dropped from the repository, though. Stacks that installed
them keep their platform versions (the default `older = "retain"` policy), and
new installations start at `default_baseline`.

## Changelog

**0.1.16**: first public release.
- Every read is a plain `GET`, with defensive field parsing.
- Lookups are batched per page; writes are batched per order (at most 100
  records a request).
- Each run logs a timing summary and walk progress.
- No empty lists or maps are stored.
- Lines of quantity 0 are skipped.

## License

Source-available under the [Business Source License 1.1](LICENSE), from
Triple C Labs GmbH (CoCoCo).

- **Anyone** may read, modify and test it in non-production use.
- **CoCoCo subscribers** may use it in production on the CoCoCo platform, for
  their own business.
- **Each release** becomes available under the Apache License 2.0 four years
  after it's published.

See [LICENSE](LICENSE) for the exact terms.
