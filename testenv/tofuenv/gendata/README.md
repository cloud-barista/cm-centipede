# gendata — test data generator

Fills the resources prepared by OpenTofu with test data, so cm-centipede has
something real to migrate:

| Target | What lands there |
|---|---|
| **bucket** | Dummy files uploaded to an object storage bucket over the S3 API |
| **filesystem** | The same dummy files transferred to a VM over SFTP |
| **database** | The `shop_db` tables and seed data, loaded with native Go drivers |

Works against **AWS**, **NCP**, **Alibaba Cloud**, **Azure** and **GCP**, selected with `--provider`.

> gendata is a **standalone Go module**, separate from the repository root
> module. Run go commands with `GOWORK=off` so they build against this module's
> own `go.mod` regardless of any `go.work` above it; the `Makefile` sets it for
> you.

---

## Quick start

```bash
# 1. The infrastructure must already exist - see ../README.md
cd tofuenv
./scripts/up.sh
./scripts/prepare.sh aws bucket

# 2. Build and run - through the wrapper, which assembles the connection info
./scripts/gen-data.sh --target bucket --provider aws
```

gendata is told where the resources are; it looks nothing up itself. The
connection info arrives as JSON on stdin, assembled by whichever environment
prepared them — [`../scripts/gen-data.sh`](../scripts/gen-data.sh) reads it
from `tofu output` and OpenBao. Running the binary directly means assembling
that yourself:

```bash
cd gendata && make build
echo '{"BucketName":"...","Region":"...","AccessKey":"...","SecretKey":"..."}' \
  | ./gendata --target bucket --provider aws --inputs-file -
```

**stdin, not a file** — the JSON holds the database password and the
object-storage secret key, and a file would leave both on disk after the run.
`--inputs-file <path>` is still accepted for a hand-written file while debugging;
put no secrets in one.

---

## Prerequisites

1. **The runner container is up and the target is prepared.**

   ```bash
   cd tofuenv
   ./scripts/up.sh
   ./scripts/prepare.sh <aws|ncp|alibaba|azure|gcp> <bucket|vm|database>
   ```

   `../scripts/gen-data.sh` reads `tofu output` through the `tofuenv-runner`
   container, so a target with no state is reported rather than guessed at.

2. **`tofuenv/.env` has `VAULT_ADDR` and `VAULT_TOKEN`.** CSP access keys are *not*
   read from `.env` — they come from OpenBao at `secret/csp/aws`, `secret/csp/ncp`,
   `secret/csp/alibaba`, `secret/csp/azure` or `secret/csp/gcp`,
   because `up.sh` blanks them in `.env` after registering them. For Azure the bucket
   target takes `AZURE_S3_ACCESS_KEY` / `AZURE_S3_SECRET_KEY` from there - the storage
   account's name and key, not the service principal. For GCP it takes
   `GCP_S3_ACCESS_KEY` / `GCP_S3_SECRET_KEY` - the HMAC key Cloud Storage's
   S3-compatible API signs with, not the service account key.

3. **Go is installed** (to build the binary).

4. **NCP managed databases need their public domain issued first.** Until then the
   `*_host` outputs are empty, and gendata skips those engines with a warning
   pointing at `./scripts/ncp-db-domain.sh`. Self-hosted MariaDB is unaffected.

---

## Usage

```bash
./gendata --target all                            # bucket + filesystem + database (AWS)
./gendata --target all --provider ncp              # the same, on NCP
./gendata --target all --provider alibaba          # the same, on Alibaba
./gendata --target all --provider azure            # the same, on Azure
./gendata --target all --provider gcp              # the same, on GCP
./gendata --target bucket                          # one target
./gendata --target database --engine mysql         # one engine
./gendata --target all --dry-run                   # generate locally, send nothing
GENDATA_DB_SIZE_MB=2048 ./gendata --target database  # fixture + 2 GB of rows
./gendata --target bucket --force                  # overwrite existing data
./gendata --target bucket --cleanup                # the reverse: empty the bucket
./gendata --target bucket,filesystem --large-only --large-files 3 --large-file-mb 10240
                                                   # add 3 × 10 GB files next to the existing data
```

`../scripts/gen-data.sh` is a thin wrapper that builds the binary first and passes
every flag straight through, which is usually more convenient.

| Flag | Default | Values |
|---|---|---|
| `--target` | `all` | `bucket`, `filesystem`, `database`, `all` |
| `--provider` | `aws` | `aws`, `ncp`, `alibaba`, `azure`, `gcp` |
| `--engine` | `all` | `mysql`, `mariadb`, `postgresql`, `mongodb`, `all` |
| `--config` | `config/config.json` | Path to the config file |
| `--inputs-file` | — | **Required.** JSON with the connection info: a path, or `-` for stdin |
| `--dry-run` | `false` | Generate dummy files only; skip upload, SFTP and DB load |
| `--force` | `false` | Skip the pre-flight checks: existing data (allows overwrite and `DROP`) and capacity |
| `--cleanup` | `false` | Delete data instead of generating it — see below. `--target bucket` only |
| `--large-file-mb` | `0` | Size of each large file in MB, `0` for none; overrides `GENDATA_LARGE_FILE_MB` — see [Large files](#large-files) |
| `--large-files` | `0` | How many large files, `0` for none; overrides `GENDATA_LARGE_FILES` |
| `--large-only` | `false` | Add only the large files, next to the data already there. `bucket`/`filesystem` only |
| `--manifest` | `runs/last-run.json` | Where the run summary is written |
| `--env-keys` | — | Print the environment variables gendata reads and exit; nothing else is required |

### `--cleanup` — emptying the bucket

`--cleanup` runs the whole thing backwards: no dummy files are generated, no pre-flight
runs (it exists to *find* data), no manifest is written, and every object in the bucket
is deleted. `--dry-run` alongside it reports the count without deleting anything.

It exists for `teardown.sh`. `ncloud_objectstorage_bucket` has no `force_destroy` — the one
`tofu/aws/bucket` sets on `aws_s3_bucket` — so NCP answers `DeleteBucket` with **409
`BucketNotEmpty`** while a single object is left, and `../scripts/teardown.sh ncp
bucket` cannot finish. It empties the bucket through gendata first, because gendata is
the only thing in tofuenv that speaks S3.

Two consequences of that job:

- **It empties the whole bucket, not just `basePrefix`.** What blocks the destroy is any
  object at all, including whatever a migration test wrote outside `gendata/`.
- **Objects go one delete call at a time.** Batching them into Multi-Object Delete would
  be faster, but NCP does not list that operation among the S3 APIs it supports.

`--target bucket` is required: naming any other target is an error rather than a no-op,
since `--target` defaults to `all` and a silent partial cleanup would be worse than a
refusal. Other CSPs are not rejected — the same bucket may be reached with any CSP's
credentials. Alibaba is the second caller: `alicloud_oss_bucket` sets `force_destroy`,
but the provider deletes only up to 1000 objects per attempt and gives up after
5 minutes, so `../scripts/teardown.sh alibaba bucket` empties it here first as well.
AWS and GCP never need this, because `force_destroy` on `aws_s3_bucket` and
`google_storage_bucket` already covers it. Neither does Azure: deleting a Blob
container deletes the blobs in it.

### Build targets

```bash
make build      # -> ./gendata
make vet
make run        # build, then run with default flags
make tidy
make clean
```

---

## How a run works

1. **Read the inputs** — `config.json` for behaviour, the `GENDATA_*` environment
   variables on top of it, and the connection info from `--inputs-file` (the
   wrapper pipes it in). Ports, `DBUser` and `DBName` left empty get gendata's
   defaults: `3306`/`5432`/`27017`, `dbadmin`, `testdb`. `MongoUser`, when set,
   replaces `DBUser` for MongoDB alone; empty means `DBUser`. `MongoURI`, when set,
   is the whole MongoDB connection string and is used as is (see below).
2. **Pre-flight capacity check** — a size that would not fit on the prepared
   volume or DB storage stops the run here. `--force` overrides it.
3. **Pre-flight existing-data check** — if the target already holds data, gendata
   stops. This matters because paths are fixed and reloading a fixture on top of an
   existing one fails or duplicates rows (`Collection.Drop` for MongoDB).
   `--force` overrides it.
4. **Run each target:**
   - `bucket` → generate, then upload to `s3://<bucket>/<basePrefix><leaf>/<type>/<file>`
   - `filesystem` → generate, then SFTP to `<basePath>/<leaf>/<type>/<file>`
   - `database` → load the `shop_db` fixture for each engine into the **prepared**
     database (`tofu output db_name`, default `testdb`), then add the bulk rows if
     `GENDATA_DB_SIZE_MB` asks for any
5. **Write the run manifest** — a summary of the last run, with no secrets, plus a
   console summary. `--manifest` sets the path, `runs/last-run.json` by default;
   `../scripts/gen-data.sh` keeps one per environment,
   `runs/<provider>-<prefix>-last-run.json`.

Destination paths carry **no per-run identifier**. Re-running therefore overwrites the
same locations instead of piling up copies, and step 3 notices the previous run.

### PostgreSQL: the tables land in a schema named after the database

On every other engine the database name from `.env` is the whole story: MySQL and
MariaDB have no separate schema layer and MongoDB has none either. PostgreSQL does, so
gendata creates **a schema with the same name as the database** — `testdb.products`,
not `public.products` — keeping one identifier from `.env` describing the fixture
container everywhere.

It is not `public` for a hard reason. On **NCP** the managed PostgreSQL master account
owns the database but has neither `USAGE` nor `CREATE` on schema `public`: that schema
belongs to `postgres` with the default `PUBLIC` grant revoked, and the account cannot
grant itself anything there. Even the pre-flight `SELECT to_regclass('public.products')`
fails with `42501 permission denied for schema public`. Owning the database is enough to
create a schema, so the fixtures get their own — and AWS, where the master account could
use `public`, follows the same layout so both CSPs stay comparable.

Two things make it work, both in `internal/database/db.go`:

- the connection string carries `options='-c search_path=<db_name>'`, so **every**
  connection the pool opens defaults to that schema — running `SET search_path` after
  connecting would only affect whichever connection served that statement;
- after creating the schema, gendata runs `ALTER ROLE CURRENT_USER IN DATABASE ... SET
  search_path`, so a later `psql` session lands there too instead of seeing an
  apparently empty database. A role may always set its own defaults, so this needs no
  superuser rights; if it fails, it is logged and the load continues.

The fixture SQL never qualifies a name, so nothing in `shop_db_pg.sql` had to change.

### MongoDB: the connection is pinned to one node

The MongoDB URI carries `directConnection=true`. Without it, NCP's managed MongoDB is
unreachable from outside even with a public domain issued.

The instance is created as `STAND_ALONE`, but it still identifies itself as a replica
set member. The driver therefore does what it normally should: it connects to the seed,
asks the server which hosts belong to the set, and switches to those — and the server
answers with its **private** domain, which only resolves inside the VPC:

```
server selection error: context deadline exceeded, current topology:
{ Type: ReplicaSetNoPrimary, Servers: [{ Addr: 49he6d.vpc.mg.naverncp.com:27017,
  Last error: dial tcp 10.10.1.9:27017: i/o timeout }] }
```

`directConnection=true` pins the driver to the address it was given and skips discovery
altogether, which is correct for a single-node target and harmless against any other
MongoDB reached through a hand-assembled `--inputs-file`.

**Alibaba** needs it for the same reason. Its MongoDB is a real replica set, and the
public address is allocated per member: the database module hands over the Primary's
as `mongodb_host`, and discovery would again switch to the members' private addresses.
A replica set there has one account, `root`, so the module also outputs
`mongodb_username` and `../scripts/gen-data.sh` passes it as `MongoUser` — the RDS
engines keep `DBUser`.

**Azure** is the one target the URI is not assembled for. Azure DocumentDB (Cosmos DB
for MongoDB vCore) hands out a `mongodb+srv://` connection string that requires TLS,
which neither a host and port nor `directConnection` can express. The database module
outputs it, admin and password filled in, as `mongodb_uri`; `../scripts/gen-data.sh`
passes it as `MongoURI`, and gendata connects with it untouched. `MongoHost` is still
sent - it is what says the engine is prepared - but only for the log.

---

## How much data — `.env`, then `config.json`

Sizes come from three places, each overriding the one before it:

```
config/config.json   <   GENDATA_* environment variables   <   command-line flags
   the defaults               what this deployment wants           what this run wants
```

In tofuenv the middle one is [`../.env`](../.env.example), under **gendata test data
size**. `gen-data.sh` sources that file with `set -a`, so gendata inherits the
variables and needs no plumbing of its own:

| Variable | Sets |
|---|---|
| `GENDATA_DUMMY_SIZE_MB` | the total over all dummy formats, in MB, split 1 MB at a time in `csv, txt, sql, json, xml, png, gif, zip` order |
| `GENDATA_DUMMY_MAX_FILES` | the most dummy files to generate, overriding `layout.maxFiles`; `0` means no limit |
| `GENDATA_DUMMY_SIZES` | per format, in MB: `png=0,gif=0,zip=100`. The named formats keep their size and the rest of the total is split over the others; `0` switches a format off. Without a total it overrides config.json format by format. Naming more than the total is an error |
| `GENDATA_LARGE_FILE_MB` | the size of each [large file](#large-files), in MB; `0` adds none |
| `GENDATA_LARGE_FILES` | how many large files; `0` adds none, and is what `.env.example` ships |
| `GENDATA_DB_SIZE_MB` | bulk rows added to each database after the fixture, in MB |

They are **not** `TF_VAR_*`: OpenTofu never reads them. In tofuenv's `.env` that
prefix means "a variable of some tofu module", and borrowing it for a value that
never reaches tofu is a claim a reader has to test to disprove.

Direct runs get the same knobs, since they are ordinary environment variables:

```bash
GENDATA_DB_SIZE_MB=500 ./gendata --target database --inputs-file -
```

A variable that is set but unparseable fails the run rather than falling back to
the config.json value — `GENDATA_DB_SIZE_MB=1G` would otherwise generate nothing
and say nothing about why. A key gendata does not recognise is a different
problem: the environment cannot reject it, it is simply never read. `gen-data.sh`
catches that by comparing the `GENDATA_` keys in `.env` against `gendata
--env-keys`, and warns.

Every run logs the sizes in effect and where they came from, and
the run manifest records the same under `origins`.

### Capacity

The sizes have to fit on what was prepared, so `gen-data.sh` sends the limits
it knows along with the connection info and gendata refuses a request over **80%**
of one:

| Target | Limit | From |
|---|---|---|
| filesystem | VM root volume | `TF_VAR_aws_vm_volume_size` (20 GB); NCP the vm module's `volume_size` output (`TF_VAR_ncp_vm_volume_size`, 50 GB), skipped for a VM built before it existed; Alibaba the vm module's `volume_size` output (`TF_VAR_alibaba_vm_volume_size`, 40 GB); Azure the vm module's `volume_size` output (`TF_VAR_azure_vm_volume_size`, 30 GB); GCP the vm module's `volume_size` output (`TF_VAR_gcp_vm_volume_size`, 30 GB) |
| database | instance storage | AWS `TF_VAR_aws_db_allocated_storage` (20 GB); NCP not checked - Cloud DB storage grows by itself; Alibaba the smaller of `TF_VAR_alibaba_db_allocated_storage` and `TF_VAR_alibaba_mongodb_storage` (20 GB each), since one figure covers every engine; Azure the smallest of `TF_VAR_azure_{mysql,postgres,mongodb}_storage_gb` (20 / 32 / 32 GB), for the same reason; GCP the smaller of `TF_VAR_gcp_{mysql,postgres}_storage_gb` (20 GB each) |

This is not tidiness. A managed instance that fills its volume goes read-only or
into `STORAGE_FULL`, and on both CSPs the way back is teardown and prepare
again. `--force` skips the check along with the existing-data one.

---

## Configuration — `config/config.json`

```json
{
  "layout":        { "folderDepth": 3, "folderBreadth": 3, "maxFiles": 1000 },
  "objectStorage": { "basePrefix": "gendata/", "concurrency": 32, "endpointOverride": "", "bucketLookup": "auto" },
  "filesystem":    { "basePath": "/home/ubuntu/testdata", "concurrency": 10, "connections": 4 },
  "generate":      { "workers": 0 },
  "dummy":         { "sizeCSV": 1, "sizeTXT": 1, "sizeSQL": 1, "sizeJSON": 1, "sizeXML": 1, "sizePNG": 1, "sizeGIF": 1, "sizeZIP": 1 },
  "large":         { "fileMB": 0, "files": 0 },
  "database":      { "sizeMB": 0, "batchSize": 1000, "idOffset": 1000000, "seed": 42, "workers": 4,
                     "weights": { "order_items": 30, "orders": 20, "reviews": 20, "customers": 12, "inventory_log": 10, "products": 8 } }
}
```

**`dummy`** — how much to generate per format, **in MB**. A value of `N` produces `N`
files of about 1 MiB each, so roughly `N` MB in total; `"sizeCSV": 10` is about 10 MB
of CSV — unless `layout.maxFiles` makes the files fewer and larger (below). All eight formats ship as `1`; set one to `0` to skip that format entirely.
Text formats (csv, json, xml, sql, txt) are filled to the exact byte target, while the
binary ones (png, gif, zip) are approximate.

**`layout`** — the destination folder tree, `folderDepth` levels deep and
`folderBreadth` wide (3 × 3 = 27 leaf folders by default). Folder names (`dir_n`) are
deterministic and files are spread round-robin across the leaves, so a run with fewer
files than leaves leaves some folders out. Shared by the bucket and filesystem targets.

`maxFiles` caps the number of dummy files; `0` means no limit. Under it every MB is one
~1 MiB file. Over it the **total size is kept and the files grow instead**:

1. More formats on than files allowed: the largest formats keep one file each, the
   rest are skipped (a `[warn]` line names them) and their size moves to the kept ones.
   Ties go csv, txt, sql, json, xml, png, gif, zip.
2. png and gif are capped at **20 MiB a file** — their encoders hold the whole image in
   memory — so they first get the files that keeps them under it, every other format
   one. The files left are split in proportion to size.
3. When the limit cannot cover what png and gif need, every format gets its
   proportional share, png and gif are cut to share × 20 MiB, and what that cuts moves
   to the other formats. With nothing else on, the total shrinks.

| `maxFiles` 1000, dummy total | Files |
|---|---|
| 8 MB | 8 × 1 MiB |
| 5000 MB | 125 per format, ~5 MiB each |
| 50000 MB | png, gif 313 × ~20 MiB; the other six 62–63 × ~100 MiB |
| 200000 MB | 125 per format; png, gif ~20 MiB, the other six ~260 MiB |

The run log's `dummy` line and the manifest's `files` show the plan that was actually
used.

**`large`** — the [large files](#large-files): `files` files of `fileMB` each; either
at `0` adds none. `.env` and the flags override it.

**`objectStorage`** — upload tuning. `concurrency` is how many objects go up at once
(most are ~1 MiB, so it is the round trips that add up); a file over 32 MiB goes up as
32 MiB parts, four at a time. `endpointOverride` points at any S3-compatible endpoint,
such as a local MinIO. `bucketLookup` is `auto`, `dns` or `path`.

**`generate`** — `workers` is how many dummy files are written at once, `0` for one
per CPU. Each file depends only on its own seed, so the files are the same whatever
the count.

**`filesystem`** — default transfer path and parallelism: `concurrency` files at once,
spread over `connections` SSH connections, since one TCP connection over a long path
caps the throughput however many requests share it. The default path is owned by
`ubuntu`, so no sudo is needed. If the vm module exports a `data_path` output, that
value wins — which is how NCP and Alibaba end up at `/root/testdata`, since their
images log in as `root`, Azure at `/home/azureuser/testdata`, its login account, and
GCP at `/home/ubuntu/testdata`.

**`database`** — the bulk phase. `sizeMB` is the only field expected to change
between runs, and `.env` carries it; the rest is tuning a deployment sets once, if
ever. `idOffset` is the primary key the generated rows start at, far above the
fixture's own ids so the two never collide and "fixture or bulk" stays answerable
from the id alone. `seed` makes a run reproducible — the same seed puts logically
identical rows into every engine, so a migration can be checked by comparing them.
`workers` is how many connections write the rows at once on MySQL, MariaDB and
MongoDB (PostgreSQL's COPY stays on one); the rows are still generated in order on one
goroutine, so the seed gives the same data whatever the count.
`weights` splits `sizeMB` across the tables by share of bytes and is normalized by
its own sum, so switching one table off does not mean rebalancing the rest.

### Large files

The dummy plan keeps files small on purpose, so nothing in it ever needs more than
one multipart upload's worth of parts — and an object over 5 GB, which S3 will not
take in a single PUT, never appears. Large files fill that gap: `files` files of
`fileMB` each, set in config.json, `.env` (`GENDATA_LARGE_FILE_MB`,
`GENDATA_LARGE_FILES`) or by flag, in that order of precedence. Either at 0 adds
none; `.env.example` ships a size of 10240 with **0 files**, so the default run adds
nothing and `GENDATA_LARGE_FILES=3` (or `--large-files 3`) is all it takes to turn
them on.

```
s3://<bucket>/<basePrefix>large/large_<MB>mb_<i>.bin
<data_path>/large/large_<MB>mb_<i>.bin
```

They sit beside the `dir_*` tree, never in it, and the size is in the name, so files
of different sizes share the folder without colliding.

**Two ways to get them.** While both are above 0, every `bucket`/`filesystem` run
adds them after the dummy set, as part of the dataset: the existing-data check covers
them along with everything under the base path, and the capacity check counts them.
`--large-only` adds **only** them, next to a dataset that is already there:

- the dummy set is neither generated nor touched;
- the existing-data check looks at the large files' own paths alone, so a populated
  bucket or VM is fine and a second identical run is refused;
- the VM check measures what is actually **in use** (SFTP `statvfs`) and refuses when
  that plus the new files would pass 80% of the volume — the volume size alone says
  nothing about the dataset already on it. A server without `statvfs` gets a warning
  and no check;
- `--target` must name `bucket` and/or `filesystem`: it defaults to `all`, and
  `database` is refused rather than quietly loading fixtures alongside.

`--force` skips these checks, as it does the others.

**Nothing is staged.** N files of 10 GB would need N × 10 GB of temp space only to be
read back once, so the bytes are produced while they are sent. Word *w* of a file is
splitmix64 of the file's seed and *w*, which gives:

- any offset without the bytes before it, so the reader offers `ReadAt` and `Size`:
  minio-go uploads its parts in parallel (32 MiB, four at a time) and pkg/sftp
  pipelines its writes, both of which a plain stream would lose;
- the same bytes on every run and to every target — a file in the bucket and its twin
  on the VM hash the same, which makes a migrated copy checkable;
- noise that does not compress, so the size that lands is the size asked for.

Files go one at a time: each is already a parallel multipart upload, and 32 of them at
once would hold 32 × 4 × 32 MiB of part buffers. Progress is reported by bytes as they
go, not per finished file. An SFTP transfer that fails mid-file starts that file over.

**On GCS every object goes up in one PUT.** minio-go does not use multipart uploads
against `storage.googleapis.com` (GCS does not take its streaming signature), so the
part size and the four parallel parts do not apply there: a large file is one request,
sent at the speed of one connection, and an upload interrupted mid-file starts that file
over. One PUT takes up to 5 TiB, so the size itself is no problem.

The manifest records them under `large` (and `largeOnly: true` for an add). Note that
an object uploaded in parts has an ETag that is not its MD5 (`…-320` for 10 GB), and a
copy uploaded with a different part size gets a different one — compare sizes or
hashes, not ETags.

### The bulk phase

`sizeMB: 0`, the default, loads the fixture and stops — what gendata did before
this existed. Above 0, the megabyte budget is turned into row counts and written
**on top of** the fixture, into `customers`, `products`, `orders`, `order_items`,
`reviews` and `inventory_log`. Parents are generated before children and
referenced by id, so the rows are referentially valid without reading anything
back; `categories` is never generated and its ids are read from the fixture.

Three things about it are worth knowing:

- **It runs after the fixture, never instead of it.** The fixture carries the
  tables, views, procedures, triggers and the multibyte rows a migration is
  actually judged on. It also has to go in first: its seed inserts reference their
  parents by hard-coded id, and bulk rows inserted first would push the
  `AUTO_INCREMENT` counter past them.

- **The insert triggers are taken out of the way.**
  `trg_after_order_item_insert` decrements product stock and writes an
  `inventory_log` row per order item — correct for a shop, but against millions of
  generated rows it triples the write volume and drives stock deep into the
  negative, at which point `trg_before_product_update` starts rejecting rows.
  PostgreSQL disables them in place (`ALTER TABLE ... DISABLE TRIGGER USER`, which
  leaves the foreign keys checking, since those are system triggers). MySQL has no
  way to disable a trigger, so gendata backs each one up with
  `SHOW CREATE TRIGGER`, drops it, and recreates it afterwards under the `sql_mode`
  it was created with. A failure to recreate is logged as an `[ERROR]` with the
  statement to run by hand.

- **The size you ask for is not the size you get.** Row counts come from per-table
  byte estimates, and every engine adds its own overhead on top. gendata measures
  what actually landed — `information_schema.TABLES`, `pg_total_relation_size()`,
  `dbStats` — and reports it, the run manifest included. That measured number,
  not the requested one, is what the next run has to fit alongside.

PostgreSQL is loaded with `COPY FROM STDIN` and MongoDB with unordered
`InsertMany`. MySQL and MariaDB get batched multi-row `INSERT`s rather than
`LOAD DATA LOCAL INFILE`, which would be faster but needs `local_infile=ON` on the
server — and both RDS and NCP ship it off, so the fast path would be refused on
every instance this environment prepares and the fallback would do all the work
anyway.

> Database TLS has no config knob: every engine negotiates **opportunistically**.
> mysql and mariadb use the driver's `TLSConfig=preferred`, postgres uses
> `sslmode=prefer`. TLS is attempted first, and a server without it still connects.
