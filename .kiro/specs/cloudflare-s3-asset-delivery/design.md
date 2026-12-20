# Design Document

## Overview

This design implements the amended `requirements.md` for `cloudflare-s3-asset-delivery`. It replaces the previous design in full. The previous design's architecture (Origin Rules Host override, Terraform Cloud and GitHub Actions applies, relaxed Public Access Block on the new bucket, an IPv6-normalized allowlist read from `cloudflare_ip_ranges`) is not carried forward.

The end state:

- `https://field.crgomez.com/docs/resume.pdf`, `/img/hero-banner.png`, and `/img/favicon.png` are served by Cloudflare through a Cloud Connector rule from the private-by-default bucket `crgomez-content`. The bucket keeps all four Public Access Block flags `true` for its whole life. Its policy grants anonymous `s3:GetObject` only on those three named keys and only from Cloudflare's 15 published IPv4 prefixes.
- The legacy bucket `crgomez.com` becomes a private archive in three stages: an interim lockdown by AWS CLI (Phase 0), soft deletion of five unreferenced objects (Phase 0), and a final lockdown once `index.html` no longer references it (Phase 2).
- Both Terraform configurations are applied by Spacelift stacks with autodeploy disabled. AWS access uses two IAM roles assumed through Spacelift's native AWS integration, with no static key in the apply path. The Terraform Cloud workspace and the auto-applying GitHub Actions workflow in `Terraform-CF-WAF` are retired.
- The published resume changes content: `crgomez-seceng-ir.pdf` (2026-01-31, 221604 bytes) is published as `docs/resume.pdf`, superseding the stale `crgomez-security-engineer.pdf` (2025-11-02, 482437 bytes).

The feature is infrastructure code plus an operational runbook. The design therefore has no Correctness Properties section; the reason is given in [Testing Strategy](#testing-strategy).

### Design-time verified facts

These facts were supplied by the owner from earlier verification or re-probed for this revision. Probes were unauthenticated.

| Fact | Value | Used by |
| --- | --- | --- |
| Regional S3 endpoint address families | `s3.us-west-2.amazonaws.com`: 8 A, 0 AAAA. `s3.dualstack.us-west-2.amazonaws.com`: 8 A, 8 AAAA | Requirement 5 criteria 3 and 12 |
| Cloudflare IPv4 list | 15 prefixes, widths `/13` (2), `/14`, `/15`, `/17`, `/18` (2), `/20` (3), `/22` (5). Re-fetched for this revision: identical set | Requirement 5 criteria 3, 8, 11 |
| `crgomez-content` name | Unclaimed globally at the previous design (`NoSuchBucket`) | Requirement 3 criteria 1 and 11 |
| Anonymous S3 error bodies | `AccessDenied` carries no bucket name; only `NoSuchBucket` does | Requirement 6 criterion 5 |
| Legacy_Bucket today | ACL `READ` to AllUsers; policy allows `Principal: "*"` `s3:ListBucket` and `s3:GetObject`; no Public Access Block; no ownership controls; SSE-S3; versioning enabled; 9 current objects, 10 versions; every object owned by the bucket owner canonical ID; missing key answers `404` | Requirements 1, 2, 11 |
| Apex and `www` | `https://crgomez.com/` returns `302` to `www` with `x-amz-cf-id` and `via: … (CloudFront)` present, so the apex is **proxied to the Amplify CloudFront origin**, not redirected at the Edge. `www` returns `200`, `cf-cache-status: DYNAMIC` | Requirement 6 criterion 15 (the apex check applies) |
| `field.crgomez.com` | No DNS record today | Requirement 6 criterion 1 |
| `index.html` references | Exactly seven `https://s3.us-west-2.amazonaws.com/crgomez.com/` URLs at lines 24, 25, 36 (`hero-banner.png?v=2`), 44 (`amplify.png`), 84, 116, 439 (`crgomez-security-engineer.pdf`). The three resume anchors have visible text "Resume". `og:url` and `twitter:url` name `https://crgomez.com/` | Requirement 7 |
| Amplify publishes repository files | Until CU-R8 (2026-12-02), every non-dot file in the checkout was served from `www.crgomez.com` with HTTP `200`, including `README.md`, the Amplify configuration file, and all six non-dot files under `tf-files/`; dot-directories returned the `404` HTML fallback. The DOC-1 text said "at least one file under `tf-files/`"; the Phase 2 pre-work probe found all six. Closed by CU-R8 (verified 2026-12-02T01:48:39Z) | Risk R-8 (closed), open item A-8 (resolved) |
| Current `tf-files/` | No `required_providers`, no lock file, `var.acl_value` defaults to `public-read`, inline `acl` on `aws_s3_bucket`, separate `aws_s3_bucket_versioning`, S3 backend `crgomez.com-state` key `crgomez/terraform.tfstate` without `encrypt` | Requirements 13 and 16 criterion 7 |
| Scanner baseline | checkov 12 passed, 1 failed (`CKV_AWS_283`); trivy `AWS-0086`, `0087`, `0091`, `0092`, `0093`, `0094`, `0132`, `0089`, `0320` | Requirement 13 criterion 6 |

### Research findings that shape the design

Each finding is cited and applied in the section named. Content was rephrased for compliance with licensing restrictions.

1. **Spacelift's Terraform FOSS workflow tool stops at Terraform 1.5.7**, the last MPL release ([stack settings](https://docs.spacelift.io/concepts/stack/stack-settings), [supported tools](https://spacelift.io/blog/spacelift-supported-tools-and-frameworks)). Config-driven `import` blocks exist from 1.5; `removed` blocks need 1.7 ([Spacelift upgrade guide summary](https://spacelift.io/blog/terraform-version-upgrade), [Terraform removing resources](https://developer.hashicorp.com/terraform/language/resources/syntax#removing-resources)). The design uses a `moved` block (Terraform 1.1+, [refactoring](https://developer.hashicorp.com/terraform/language/modules/develop/refactoring)) as the "equivalent declarative construct" Requirement 13 criterion 12 allows. See open item A-1.
2. **Push policies are paid-only** ([push policy](https://docs.spacelift.io/concepts/policy/push-policy); the [pricing page](https://spacelift.io/pricing) lists "Policy as Code engine" under Starter). Without a push policy, Spacelift sends no commit status for a push it ignores; the `notify` rule that would send one is a push-policy rule. A Site-only pull request therefore receives no AWS_Stack status on the Free plan, so branch protection cannot require the Spacelift check directly. The design adds a gate workflow; see open item A-2.
3. **Fork pull requests trigger no Spacelift run by default**; allowing them takes an explicit `allow_fork` push-policy rule ([push policy, "Allow forks"](https://docs.spacelift.io/concepts/policy/push-policy)). The Free plan therefore satisfies Requirement 15 criterion 12 by default.
4. **Trigger scoping without policies** uses the stack project root plus optional project globs ([stack settings, project root and globs](https://docs.spacelift.io/concepts/stack/stack-settings)). AWS_Stack sets project root `tf-files/` and no globs.
5. **Spacelift-managed state can only be chosen at stack creation**, and an existing state file can be imported at that point; any `backend` block makes initialization fail ([state management](https://docs.spacelift.io/vendors/terraform/state-management)). Stacks are therefore created with the imported state before the migration Change_Units merge. See open item A-6.
6. **Read and write attachments.** Read attachments are used for Initialize and Plan; write attachments for Apply, task Perform, and destructor Destroy. Spacelift passes an External ID of the form `<account>@<integration-id>@<stack-slug>@read|write`. The trusted principal is a Spacelift-owned AWS account, and Spacelift uses different accounts for EU-hosted (`spacelift.io`) and US-hosted (`us.spacelift.io`) tenants. The design therefore commits no value: the Operator reads the principal from the Spacelift integration screen and supplies it as `var.spacelift_aws_account_id` ([AWS integration setup](https://docs.spacelift.io/getting-started/integrate-cloud/AWS), [AWS integration](https://docs.spacelift.io/integrations/cloud-providers/aws), [Cloud integrations announcement](https://spacelift.io/blog/spacelift-cloud-integrations)).
7. **Stack dependencies queue a dependent tracked run whenever the upstream stack gets a tracked run**, and a failed upstream run cancels the chain ([stack dependencies](https://docs.spacelift.io/concepts/stack/stack-dependencies)). A tracked run with no changes goes straight to finished; one with changes waits as unconfirmed when autodeploy is off ([tracked runs](https://docs.spacelift.io/concepts/run/tracked)).
8. **Cloudflare provider v4.** `cloudflare_cloud_connector_rules` was added in v4.41.0 and changed from set to list in v4.52.0. Rule fields are `expression`, `provider` (`aws_s3`), `enabled`, `description`, and `parameters { host }` ([v4.52.10 resource doc](https://github.com/cloudflare/terraform-provider-cloudflare/blob/v4.52.10/docs/resources/cloud_connector_rules.md), [CHANGELOG](https://github.com/cloudflare/terraform-provider-cloudflare/blob/v4.52.10/CHANGELOG.md)). The latest v4 release is 4.52.10. The v4 ruleset schema places no lower bound on `status_code_ttl.value`, so `-1` validates. `cloudflare_zone_settings_override` restores the captured `initial_settings` for the overridden keys on destroy, and it reads zone details on refresh (provider source, `resource_cloudflare_zone_settings_override.go`). Both configurations pass `terraform validate` under Terraform 1.5.7 with `aws` 6.73.0 and `cloudflare` 4.52.10.
9. **Cache rule TTL semantics.** In `status_code_ttl`, `0` means no-cache and `-1` means no-store; `respect_origin` honors the origin `Cache-Control` ([cache rule settings](https://developers.cloudflare.com/cache/how-to/cache-rules/settings/)).
10. **Cloud Connector.** It requires a proxied record, rewrites `Host`, applies no caching, is evaluated last and wins over earlier rules that changed the same setting, and is described as needing a publicly accessible bucket. The page title carries "(Beta)" while the availability table says GA on all plans with 10 rules on Free ([Cloud Connector](https://developers.cloudflare.com/rules/cloud-connector/)). The providers page says subdomain-style S3 hostnames connect over HTTPS under Full or Full (strict), requires dot-free bucket names for Full (strict), and suggests restricting the bucket to Cloudflare IP addresses ([supported providers](https://developers.cloudflare.com/rules/cloud-connector/providers/)).
11. **Phase order.** `http_request_firewall_custom` runs before `http_request_cache_settings` and `http_request_cloud_connector` ([phases list](https://developers.cloudflare.com/ruleset-engine/reference/phases-list/)).
12. **Automatic SSL/TLS.** Zones may be in an automatic encryption-mode setting (`ssl_automatic_mode = auto`) that upgrades the mode on its own and never downgrades; setting it to `custom` opts out. The same page notes that a configuration rule can set the mode per hostname instead of zone-wide ([encryption modes](https://developers.cloudflare.com/ssl/origin-configuration/ssl-modes/)).
13. **Cloudflare token permission groups** ([API token permissions](https://developers.cloudflare.com/fundamentals/api/reference/permissions/)): zone-level `DNS Write`, `Zone Settings Edit`, `Zone WAF Edit`, `Cache Rules Edit`, `Transform Rules Edit`, `Cloud Connector Edit`, and `Zone Read`. Zone Read is needed because `cloudflare_zone_settings_override` reads zone details. See open item A-4.
14. **GitHub branch protection** is available for private repositories only on paid GitHub plans; on GitHub Free it covers public repositories only ([about protected branches](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/defining-the-mergeability-of-pull-requests/about-protected-branches)). See open item A-3.
15. **AWS public-policy evaluation.** A policy conditioned on `aws:SourceIp` is non-public unless a range is broader than `/8` (IPv4) or `/32` (IPv6) ([Blocking public access, "The meaning of public"](https://docs.aws.amazon.com/AmazonS3/latest/userguide/access-control-block-public-access.html)). `aws:PrincipalType` is `Anonymous` for unsigned requests ([global condition keys](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_condition-keys.html#condition-keys-principaltype)). A `BucketOwnerEnforced` log destination needs a bucket policy for `logging.s3.amazonaws.com` ([enable server access logging](https://docs.aws.amazon.com/AmazonS3/latest/userguide/enable-server-access-logging.html)). S3 bucket-level API calls are CloudTrail management events ([S3 CloudTrail events](https://docs.aws.amazon.com/AmazonS3/latest/userguide/cloudtrail-logging-s3-info.html)), and Event History keeps 90 days ([viewing events](https://docs.aws.amazon.com/awscloudtrail/latest/userguide/view-cloudtrail-events.html)).
16. **`aws_s3_bucket.acl` is Optional and Computed** in provider v6 and is deprecated; removing it from configuration produces no diff (provider source `internal/service/s3/bucket.go`). The v6 upgrade guide changes nothing else this configuration uses ([v6 upgrade guide](https://github.com/hashicorp/terraform-provider-aws/blob/main/website/docs/guides/version-6-upgrade.html.markdown)).
17. **Lifecycle `expiration.date` needs a full RFC 3339 timestamp (found in CU-A6).** The `aws` 6.73.0 documentation for `aws_s3_bucket_lifecycle_configuration` describes `expiration.date` as a date, but the schema type is an RFC 3339 timestamp: `date = "2026-12-29"` fails `terraform validate` with "Invalid RFC3339 String Value", and `date = "2026-12-29T00:00:00Z"` validates. S3 accepts only midnight UTC for a lifecycle date. `NoncurrentVersionExpiration` has no date form, only a day count, which is the cause of deviation DV-17.

### Owner-overridable design decisions

| ID | Decision | Rationale | Alternative |
| --- | --- | --- | --- |
| O-1 | Define both Spacelift stacks, integrations, and the context **in the UI**, with the configuration recorded in [Spacelift configuration](#spacelift-configuration) | No third stack on the Free plan; the stack that would manage stacks would itself need an admin credential and its own bootstrap | An administrative stack using the `spacelift` provider gives drift visibility and reviewable diffs at the cost of a third stack and a Spacelift API credential in it |
| O-2 | Workflow tool **Terraform FOSS 1.5.7**. Confirmed by the owner on 2026-11-23T07:15:51Z (task 4.2): Terraform FOSS 1.5.7 with the `moved` block in CU-A1; OpenTofu rejected | Requirements are written against Terraform; 1.5.7 supports `import` and `moved` | OpenTofu vendor (supports `removed` blocks), at the cost of renaming every `terraform` command in the requirements |
| O-3 | Negative_Access_Test lives **outside the repository** as an Operator tool; its full source is in this document | Phase 0 runs it before any pull request exists, and Requirement 16 criterion 2 admits no other path in infrastructure Change_Units. No amendment needed | Commit it under `tf-files/tests/`, which is inside the infrastructure path but would trigger no-op AWS_Stack runs |
| O-4 | Negative_Access_Test in **Python 3 standard library** | CIDR membership (Requirement 11 criterion 7) and header assertions are awkward in POSIX shell; `urllib` never reads AWS credentials | `curl` plus POSIX shell |
| O-5 | The Published_Document list and Cloudflare_Range_Allowlist are **JSON files under `tf-files/`** read by Terraform with `jsondecode(file())` | One source of truth read by Terraform, the Synthetic_Check, the Range_Drift_Workflow, and the Negative_Access_Test; a script can rewrite JSON safely | HCL `locals`, which a workflow cannot edit safely |
| O-6 | Range_Drift_Workflow **opens an issue**, not a pull request | Needs `issues: write` only; a pull request needs `contents: write` plus the repository setting that lets Actions create pull requests | Pull request mode, allowed by Requirement 5 criterion 16 |
| O-7 | Log_Bucket `crgomez-content-logs`, log prefix `crgomez-content/` | Dot-free, names the source | Any dot-free name |
| O-8 | Integration roles `spacelift-crgomez-plan` and `spacelift-crgomez-apply` | Readable in CloudTrail | Any name |
| O-9 | Set `ssl_automatic_mode = "custom"` with `ssl = "strict"` | Keeps Cloudflare's automatic scanner from changing a Terraform-managed value | Leave automatic mode on; it never downgrades |
| O-10 | Add `abort_incomplete_multipart_upload` (7 days) to both lifecycle configurations | Remediates `CKV_AWS_300` per Requirement 13 criterion 9 at no cost | Record an accepted exclusion |
| O-11 | Stack label `feature:ignore_runtime_config` on both stacks | A pull request cannot change the runner image, hooks, or project root through `.spacelift/config.yml` | Allow runtime config |
| O-12 | Cache purges use the Cloudflare dashboard or a separate local token holding only `Cache Purge` on the zone | Keeps purge authority out of Spacelift | Add Cache Purge to the Spacelift token (requires amending Requirement 15 criterion 20) |
| O-13 | Identifiers are variables with a live account guard. Terraform_AWS declares `var.aws_account_id` (exactly 12 digits, no default), builds every account-bearing ARN from it, and sets `allowed_account_ids = [var.aws_account_id]` in the `aws` provider, so the provider refuses to plan or apply against any other account. AWS_Stack supplies it as the non-secret environment variable `TF_VAR_aws_account_id`; local `terraform validate` and `plan` take it from `~/crgomez-ops/config.env`. Spacelift's AWS principal is `var.spacelift_aws_account_id` with no default, read from the Spacelift integration screen. Operator scripts source `config.env` (`EXPECTED_ACCOUNT_ID`, `EXPECTED_CANONICAL_ID`, `AWS_PROFILE_NAME`, `AWS_REGION`), which is written from live reads and confirmed by the owner before Phase 0; `lib.sh` aborts unless the live `sts get-caller-identity` account equals `EXPECTED_ACCOUNT_ID` | The repository is public and indexed by a third party (Greptile), so it carries no literal account ID or canonical user ID. The target is still named at approval time: it is read live and checked against an expected value the owner confirmed, and a guard is only meaningful because a human confirmed what it expects | Literals in the repository, which name the target without a lookup but publish the identifiers |

### Owner decisions D-1 to D-3 (decided)

This section was titled "Owner decisions still open (pending)" until DOC-1. The owner decided all three on 2026-11-23 (task 4.4). D-2 and D-3 keep the proposed default; D-1 adds one exclusion to it.

| ID | Question | Decision | Status |
| --- | --- | --- | --- |
| D-1 | Scanner_Gate composition beyond the required-zero list | Observed results on the planned configuration are in [Scanner_Gate](#scanner_gate-observed-and-predicted-results): the final-state configuration produces exactly the permitted set (`AWS-0132` on both buckets with SSE, `AWS-0089` and `AWS-0320` on Legacy_Bucket). Remediate `CKV_AWS_300` (O-10; done in CU-A3). Accept one new exclusion, checkov `CKV_AWS_70` on `aws_s3_bucket_policy.content` only, which fires in plan-JSON scanning because that policy uses `Principal: "*"`. Reason: the anonymous grant names exactly three keys and is conditioned on the Cloudflare IPv4 ranges, an explicit Deny covers every other key and `s3:GetObjectVersion`, and Requirement 5 criterion 1 requires `Principal: "*"`, so the check cannot be remediated without breaking the design. Accept nothing else new beyond `CKV_AWS_70`. The interim Legacy PAB findings (`CKV_AWS_54`, `CKV_AWS_56`, `AWS-0087`, `AWS-0093`) expire at CU-A5, and the CU-A5 authoring scan no longer raises them. Confirmation (DOC-2): `CKV_AWS_70` fired on the CU-A4 plan JSON on `aws_s3_bucket_policy.content` only and was admitted to the permitted set (RL-SCAN-CUA4-001). The plan JSON was rebuilt from Spacelift's planned resource changes because Spacelift has no plan-JSON export (DV-9); the owner accepted that basis on 2026-12-16. The final-state scan passed (RL-SCAN-001) | **Decided** 2026-11-23T07:16:55Z, with the `CKV_AWS_70` exclusion; **confirmed** 2026-12-06 (RL-SCAN-CUA4-001), basis accepted 2026-12-16 |
| D-2 | `AWS-0089` on Log_Bucket | Accept, scoped to Log_Bucket, with the reason that logging the log bucket needs another log bucket. trivy 0.76.2 does not raise it today, so this is a standing pre-approval | **Decided** 2026-11-23T07:16:55Z, default accepted |
| D-3 | IAM read on Apply_Role | Keep "no `iam:*`". Spacelift uploads the planned workspace and applies it after confirmation, and Terraform applies a saved plan without refreshing unchanged resources, so the imported roles are not read during apply. If the first confirmed apply after CU-A2 fails on an IAM read, grant the four IAM read actions on the two role ARNs to Apply_Role and amend criterion 9 from "no `iam:*`" to "no IAM write action" (open item A-11, folded by DOC-2 only if this contingency triggers) | **Decided** 2026-11-23T07:16:55Z, default accepted. **Held** at task 7.13: the CU-A2 apply (6 imports) needed no IAM read, so the contingency did not trigger and A-11 is not folded |

### Phase 1 and Phase 2 decisions and deviations (DOC-2)

DOC-2 records the owner decisions and deviations made while Phases 1 and 2 ran. Each row names the sections and requirement criteria it changed; the amendments are listed again under [Open items](#open-items-requiring-a-requirements-amendment) (A-15 to A-22).

| ID | Decision or finding | Decided | Effect on the spec |
| --- | --- | --- | --- |
| DV-1 | Terraform Cloud unavailable. The Terraform Cloud UI was no longer available after the IBM migration, so workspace `terraform-cf-waf` could not be locked and its state could not be pulled. The `Terraform-CF-WAF` apply workflow was disabled in place of the lock (risk R-12), Cloudflare_Stack was created with empty Spacelift-managed state, and CU-C1 rebuilt the state with one `import` block for the existing geo-block ruleset. The Cloudflare API token and the Spacelift_Context were created before the stack. The Terraform Cloud token behind `TF_API_TOKEN` cannot be revoked without Terraform Cloud; deleting the secret and the workflow file removed every use of it | Owner, 2026-11-28 | R15.16, R15.22, R16.6 step 4, R16.8 amended and R15.30 added (A-15); [Phase 1 step 4](#phase-1-step-4-cloudflare-state-migration-requirement-15-criteria-16-21-22); CU-C1; R-12; tasks 7.15 to 7.20 and 7.29 |
| DV-2 | Ruleset ID for the CU-C1 `import` block. It was taken from the existing resource name, which `cf-terraforming` generated in 2023 as `terraform_managed_resource_<RULESET_ID>`, not from a read-only lookup with the new token (no local Cloudflare token existed). The CU-C1 Proposed_Run refresh confirmed it: 1 to import and no attribute diff. The ID stays out of this file | Agent, 2026-11-28 | [CU-C1](#cu-c1-cloudflare-migration-requirement-15-criteria-15-16-21); task 7.29 |
| DV-3 | CU-G1 pre-merge fixes for two Greptile P1 findings on PR #14: fail closed when the pull request files list may be truncated (3,000-file cap), and run on `edited` so a pull request retargeted to `master` gets a `tf-gate` check | Owner, 2026-11-29 | [tf-gate workflow](#branch-protection-and-the-tf-gate-workflow) |
| DV-4 | CU-G2: `tf-gate` accepts the AWS_Stack check only from check runs created by the Spacelift GitHub App (app ID 1021393) and no longer reads commit statuses; the job drops `statuses: read` | Owner, 2026-11-29 (PR #15) | tf-gate workflow; credential map; task 7.30 and 7.31 |
| DV-5 | GitHub Actions hardening on `crgomez/AmplifyAppResume`: fork pull request workflow runs from every outside collaborator wait for owner approval (`all_external_contributors`), the default `GITHUB_TOKEN` is read-only, and Actions cannot approve pull requests | Owner, 2026-11-30 | Risk R-13 |
| DV-6 | CU-G3: Spacelift reports a zero-change Proposed_Run as conclusion `neutral` with title "Plan contains no changes", which the CU-G2 gate failed. `tf-gate` now also accepts that exact title on a `neutral` check run from the Spacelift app | Owner, 2026-11-30 (PR #18) | R15.23 and R15.25 amended (A-16); tf-gate workflow; tasks 7.32 and 7.33 |
| DV-7 | CU-R8: a repository-root `amplify.yml` copies the eight Site files into `dist/` and publishes only `dist/`, so Amplify no longer serves repository files. Placed before CU-A3 so no `.tf` file added later was ever published | Owner, 2026-12-02 (PR #19) | R15.4 simplified, R7.7 reason corrected, R16.2 exception added (A-18); risk R-8 closed; A-8 resolved; tasks 9.5 and 9.6 |
| DV-8 | `DenyInsecureTransport` on both bucket policies (Greptile PR #20 P2, owner "option 1"). The Content_Bucket policy is created by CU-A3 as a deny-only policy (owner "option 2"), so CU-A4 updates it in place instead of creating it (plan 0 to add, 1 to change, 0 to destroy). CU-A4's Requirement 5 criterion 13 precondition therefore selects only Deny statements that carry `NotResource` (`can(s.NotResource)`); without that filter the new Deny, which uses `Resource`, made the check fail | Owner, 2026-12-02 | R3.9 and R5.13 amended, R5.20 added, R16.9 step 3 amended (A-17); CU-A3, CU-A4, rendered policies; tasks 9.3 and 11.1 to 11.4 |
| DV-9 | Spacelift has no plan-JSON export: the GraphQL `Run` type has no plan-JSON field and spacectl 1.30.0 has no export command. PR #21 (CU-A4) merged before task 11.2, so the plan JSON was rebuilt from `Run.changesV3(input:{changePhase:PLAN})`, which returns the unhashed before and after values of changed attributes, and task 11.3 ran after the apply. For a later Change_Unit that needs plan JSON, a temporary `after_plan` hook that prints a filtered `terraform show -json` on one triggered Proposed_Run is the other option; either way the pull request does not merge before the inspection passes | Owner, 2026-12-02; rebuilt basis accepted 2026-12-16 | R13.13 amended (A-21); [Scanner_Gate](#scanner_gate-observed-and-predicted-results); tasks 11.2 to 11.4 |
| DV-10 | `range-drift` job concurrency group `delivery-checks-range-drift` with `cancel-in-progress: false` (Greptile PR #21 P2), so overlapping scheduled and dispatched runs cannot both see no open issue and open duplicates | Owner, 2026-12-02 | [Delivery-checks workflow](#delivery-checks-workflow-range_drift_workflow-and-synthetic_check) |
| DV-11 | CU-C2a and a customer ACM certificate for the Amplify origin. Task 12.3 found the origin serving an expired Amplify-managed certificate, so Full (strict) would have returned 526. A DNS-validated ACM certificate in `us-east-1` was requested, CU-C2a added its validation CNAME (DNS only), and the Amplify domain was switched to it | Owner "option 1", 2026-12-06 | R6.17 added (A-22); risk R-1; [CU-C2a](#cu-c2a-acm-validation-record-for-the-origin-certificate); [SSL pre-checks](#ssl-pre-checks-and-526-rollback-requirement-6-criteria-14-16); tasks 12.6 to 12.8 |
| DV-12 | Spacelift Free-tier limits found during Phase 2: Spacelift tasks are unavailable, so the CU-C3 rule inventory (task 13.1) came from the owner's dashboard check instead of a task; listing ignored runs is unavailable ("Your billing tier does not support listing ignored runs"), so a Site-only merge is checked through the stack's tracked commit and the absence of runs and check runs; plan JSON as in DV-9 | Recorded 2026-12-10 | [Spacelift Free-plan verdicts](#spacelift-free-plan-verdicts); CU-C3 inventory; tasks 13.1, 14.2 |
| DV-13 | Facebook Sharing Debugger substitute. The owner has no Facebook account, so for Requirement 7 criterion 9 and Requirement 8 criterion 2 the page and its `og:image` were fetched with Facebook's crawler user agent `facebookexternalhit/1.1`, following redirects. This shows what Facebook's crawler receives; it does not refresh Facebook's cached preview | Owner, 2026-12-16 | R7.9 and R8.2 amended (A-20); [Site repoint](#site-repoint-requirement-7), [Final lockdown checks](#final-lockdown-checks-requirement-8); tasks 14.6, 15.1 |
| DV-14 | Amplify PR previews stay on during development and are turned off at project close-out. They do not run while the repository is public and the app has an IAM service role ([PR previews](https://docs.aws.amazon.com/amplify/hosting/userguide/pr-previews.html)), so a local copy of the eight Site files served with `python3 -m http.server` is the working UI check | Owner, 2026-12-02; turn-off approved 2026-12-20 | Close-out item. Turn-off on `master` done 2026-12-20T22:34Z by the owner: one `update-branch` call that changed only the PR preview setting (RL-AMPLIFY-001) |
| DV-15 | Amplify findings. Builds arrive through the Amplify GitHub App, not through repository webhooks: the one live webhook for the current app answers 400 and builds still run. Three webhooks for deleted Amplify apps were removed on 2026-12-02 and builds continued (job 69). `amplify/team-provider-info.json` still names a deleted app and the backend phase still runs `amplifyPush --simple`; both are out of scope. The earlier inference that builds used a legacy OAuth connection is superseded | Owner-approved removal, 2026-12-02 | Risk R-8; Run Log RL-HOOKS-001 |
| DV-16 | Optional follow-ups, not part of this spec and not applied: (1) strip `x-amz-version-id`, `x-amz-server-side-encryption`, and `x-amz-bucket-region` on `field.crgomez.com` by extending `cloudflare_ruleset.response_headers`; (2) if the domain sends no mail, publish SPF `v=spf1 -all` on the apex and DMARC `v=DMARC1; p=reject;` at `_dmarc`; (3) the residual `tf-gate` trust risk (R-13); (4) re-evaluate the Free-tier assumptions if the Spacelift plan changes; (5) the reverted `sensitive()` wrap on the trust policies (see CU-A2) | Owner, 2026-12-16 | None until adopted |

### Close-out decisions and deviations (DOC-3)

DOC-3 records the decisions made for task 19.1 and the project close-out. On 2026-12-16 the owner chose to run task 19.1 as an S3 Lifecycle configuration delivered through the normal Change_Unit process (CU-A6) instead of a manual delete, and on 2026-12-20 approved CU-A6 as drafted ("option 1"). The amendments are listed again under [Open items](#open-items-requiring-a-requirements-amendment) (A-23 to A-25).

| ID | Decision or finding | Decided | Effect on the spec |
| --- | --- | --- | --- |
| D-4 | Role scope for Legacy_State_Bucket. Plan_Role's S3 bucket-level read set and Apply_Role's existing bucket-configuration write set (`S3BucketConfiguration`) also cover `arn:aws:s3:::crgomez.com-state`, the bucket ARN only. No delete action, no object ARN, no object action, and no new action. The role change was applied out of band with owner credentials under Requirement 15 criterion 11, from the exact policy documents that `tf-files/spacelift-iam.json` at the CU-A6 commit renders, before the CU-A6 pull request opened; the CU-A6 Proposed_Run and tracked run then planned no change to either role policy | Owner, 2026-12-20 | R15.8, R15.9 and the Apply_Role glossary entry amended (A-23); [credential map](#credential-map); [`spacelift-iam.json`](#tf-filesspacelift-iamjson) |
| D-5 | Scanner exclusions for CU-A6: trivy `AWS-0089` (no access logging) and `AWS-0320` (dotted bucket name), scoped to `aws_s3_bucket.legacy_state` only, no expiry. Reasons: the bucket holds no live data and CU-A6 empties it; access logging needs a target bucket and a log-delivery grant, and CloudTrail management events already record configuration changes; the name predates this feature, S3 cannot rename a bucket, and no client addresses it by virtual-hosted HTTPS after the state migration. `AWS-0132` on `aws_s3_bucket_server_side_encryption_configuration.legacy_state` is already in the permitted set, which gives `AWS-0132` no bucket scope | Owner, 2026-12-20 | R13.7 amended (A-24); [Scanner_Gate](#scanner_gate-observed-and-predicted-results) |
| DV-17 | Task 19.1 timing (owner-accepted, irreversible). `NoncurrentVersionExpiration` has no date option (research finding 17), so if the CU-A6 tracked run is confirmed before 2026-12-28T19:45Z (30 days after the CU-A1 gate), the four older noncurrent versions of `crgomez/terraform.tfstate`, written in 2022 and not held in Operator Records, are deleted before the 30-day trigger. The current version, which is the rollback copy and is also kept in Operator Records, is retained until 2026-12-29 by the `expire-legacy-state` date. As run: the tracked run was confirmed on 2026-12-20, so the deviation applies | Owner, 2026-12-16 (lifecycle) and 2026-12-20 (timing) | R15.19 amended (A-25); [CU-A6](#cu-a6-legacy_state_bucket-retention-by-s3-lifecycle-requirement-15-criterion-19); task 19.1 |

With the same decision the owner treated Requirement 13 criterion 4 as not binding for CU-A6, because this feature did not create `crgomez.com-state` through the AWS CLI, so the four zero-change imports and the one new lifecycle resource ship as a single Change_Unit rather than being split.

Close-out status (2026-12-20): Amplify PR previews on `master` are off; the owner ran the turn-off (DV-14) at 22:34Z (RL-AMPLIFY-001). Merged branches and their worktrees were cleaned up locally; the owner deleted the two merged remote branches, verified gone at 22:42Z (RL-BRANCH-CLEANUP-003). Task 19.1 stays open until the completion check reports zero versions and zero delete markers.

## Architecture

### Component diagram

```mermaid
flowchart TB
  subgraph Visitor["Visitors and scrapers"]
    V["Browser, social scraper, AI agent"]
  end

  subgraph CF["Cloudflare zone crgomez.com (Terraform_Cloudflare, Cloudflare_Stack)"]
    GEO["http_request_firewall_custom<br/>geo-block CN IR RU BY KP AF VE JM<br/>(existing, unchanged)"]
    CR["Cache_Rule http_request_cache_settings<br/>cache=true, respect_origin, 400-599 → -1"]
    CC["Cloud_Connector_Rule aws_s3<br/>host crgomez-content.s3.us-west-2.amazonaws.com"]
    RH["http_response_headers_transform<br/>remove x-amz-id-2, x-amz-request-id"]
    DNS["CNAME field → crgomez-content.s3.us-west-2.amazonaws.com<br/>proxied, TTL auto"]
    SSL["Zone SSL/TLS full (strict), ssl_automatic_mode custom"]
  end

  subgraph AWS["AWS us-west-2 (Terraform_AWS, AWS_Stack)"]
    CB["Content_Bucket crgomez-content<br/>BucketOwnerEnforced, PAB 4×true, versioning, AES256"]
    POL["Content_Bucket policy<br/>Allow GetObject on named keys if aws:SourceIp ∈ CF IPv4<br/>Deny anonymous GetObject/GetObjectVersion NotResource named keys<br/>Deny every request without TLS"]
    LB["Log_Bucket crgomez-content-logs<br/>PAB 4×true, 90-day expiry, TLS-only policy"]
    LEG["Legacy_Bucket crgomez.com<br/>interim → final: no policy, ACL private, PAB 4×true"]
    ROLES["Plan_Role (read) / Apply_Role (S3 bucket config)"]
  end

  subgraph Pipeline["Change control"]
    GH["GitHub: AmplifyAppResume (public), Terraform-CF-WAF (private)"]
    SL["Spacelift: AWS_Stack, Cloudflare_Stack<br/>autodeploy off, managed state"]
    GA["GitHub Actions: tf-gate, delivery-checks<br/>(no AWS or Cloudflare credential)"]
  end

  AMP["Amplify Hosting → www.crgomez.com<br/>publishes only dist/ (amplify.yml, CU-R8)"]

  V -->|"https://field.crgomez.com/docs/resume.pdf"| GEO --> CR --> CC
  CC -->|"HTTPS, Host rewritten, IPv4 source in CF range"| CB
  CB --- POL
  CB -->|server access logs| LB
  CC -.->|response| RH -.-> V
  DNS -.-> CC
  SSL -.->|governs edge-to-origin TLS| CC
  V -->|"https://www.crgomez.com/"| AMP
  GH --> SL
  SL -->|"AssumeRole @read / @write"| ROLES
  ROLES -.-> CB
  ROLES -.-> LB
  ROLES -.-> LEG
  SL -->|"CLOUDFLARE_API_TOKEN (context secret)"| CF
  GA -->|"unauthenticated GET"| GEO
```

### Credential map

| Actor | Credential | Scope | Where it lives |
| --- | --- | --- | --- |
| AWS_Stack plan phase (tracked and proposed runs) | Plan_Role session via `…@read` External ID | S3 bucket-level read on the four bucket ARNs (Legacy_State_Bucket added by CU-A6, D-4); four IAM read actions on the two role ARNs | Spacelift, minted per run |
| AWS_Stack apply phase | Apply_Role session via `…@write` External ID | S3 bucket-configuration read and write on the four bucket ARNs (D-4); no delete action, no object action; no IAM action | Spacelift, minted per run |
| Cloudflare_Stack (plan and apply) | Cloudflare API token | Only the zone with the crgomez.com zone ID; groups in [Cloudflare token](#cloudflare-api-token) | Write-only secret in Spacelift_Context `cloudflare-zone-token`, attached only to Cloudflare_Stack |
| Operator | Owner AWS credentials (the AdministratorAccess IAM user) | Phase 0, role bootstrap, object content, Owner_Access_Check, CloudTrail reads | Operator workstation only |
| Operator | Cloudflare dashboard session; optional local purge token (`Cache Purge` on the zone) | Purges, rule inventories, SSL read | Operator workstation only |
| GitHub Actions | `GITHUB_TOKEN` with per-job permissions; default token read-only (DV-5) | Read repository; create issues (drift job); read pull requests and checks (gate job, which reads no commit status since CU-G2) | GitHub |
| Negative_Access_Test | None | Unsigned requests only | Operator workstation, empty environment |

The Cloudflare_Stack has no read/write split: Spacelift exposes context variables to every phase, so a Proposed_Run sees the edit-capable token. That is acceptable because `Terraform-CF-WAF` is private, only the owner can push branches, and fork pull requests trigger no run (risk R-4).

### Request flow: published document, cache miss

```mermaid
sequenceDiagram
  participant B as Visitor
  participant E as Cloudflare Edge
  participant S as S3 crgomez-content
  B->>E: GET https://field.crgomez.com/docs/resume.pdf
  Note over E: http_request_firewall_custom (geo-block) runs first
  Note over E: Cache_Rule marks request cacheable, lookup MISS
  Note over E: Cloud Connector routes to aws_s3 target, rewrites Host
  E->>S: GET /docs/resume.pdf, Host crgomez-content.s3.us-west-2.amazonaws.com, IPv4 source in CF range
  S->>S: Allow matches key and aws:SourceIp, Deny does not apply (key in NotResource)
  S-->>E: 200 application/pdf, Cache-Control max-age=3600, Content-Disposition, x-amz-request-id, x-amz-id-2
  Note over E: response transform removes x-amz-request-id and x-amz-id-2
  Note over E: stored for 3600 s (respect_origin)
  E-->>B: 200 with cf-ray, cf-cache-status MISS
```

### Request flow: refusal paths

```mermaid
sequenceDiagram
  participant A as Caller
  participant E as Cloudflare Edge
  participant S as S3
  Note over A,S: 1. Direct to origin, bypassing the Edge (Requirement 5 criterion 5)
  A->>S: GET crgomez-content.s3.us-west-2.amazonaws.com/docs/resume.pdf
  S-->>A: 403 AccessDenied (aws:SourceIp outside allowlist or absent)
  Note over A,S: 2. Through the Edge, unpublished key such as the Canary_Object (Requirement 6 criterion 5)
  A->>E: GET field.crgomez.com/docs/access-canary.txt
  E->>S: GET /docs/access-canary.txt
  S-->>E: 403 AccessDenied (no Allow, explicit anonymous Deny)
  E-->>A: 403, not stored (status_code_ttl -1)
  Note over A,S: 3. Version-specific read of a published key (Requirement 5 criterion 6)
  A->>E: GET field.crgomez.com/docs/resume.pdf?versionId=…
  E->>S: GET /docs/resume.pdf?versionId=…
  S-->>E: 403 (s3:GetObjectVersion is never allowed anonymously)
  E-->>A: 403
  Note over A,S: 4. Geo-blocked caller (Requirement 12 criterion 3)
  A->>E: GET field.crgomez.com/docs/resume.pdf from a listed country
  E-->>A: 403 Cloudflare block page, cache and origin never consulted
```

### Phase and Change_Unit map

```mermaid
flowchart LR
  P0["P0 Phase 0 (AWS CLI)<br/>R1 interim lockdown<br/>R2 deletions<br/>NAT run 1"]
  P11["P1-1 Operator procedure<br/>Free-plan check, state-bucket hardening,<br/>AWS_Stack creation with imported state,<br/>role bootstrap, integrations"]
  A1["CU-A1 AWS state migration"]
  A2["CU-A2 AWS import"]
  C1["P1-4 Cloudflare_Stack creation<br/>+ CU-C1 Cloudflare migration (state by import, DV-1)"]
  BP["P1-5 Branch protection<br/>(+ CU-G1 tf-gate workflow, A-2;<br/>CU-G2 app filter, CU-G3 zero-change)"]
  R8["CU-R8 Amplify publishes only Site files"]
  A3["CU-A3 Content_Bucket + Log_Bucket<br/>(+ deny-only Content_Bucket policy)"]
  MIG["P2-2 Content migration (Operator)"]
  A4["CU-A4 Content policy + delivery-checks workflow"]
  C2A["CU-C2a ACM validation CNAME<br/>(customer origin certificate)"]
  C2["CU-C2 SSL full (strict) alone"]
  C3["CU-C3 field DNS, Cloud Connector,<br/>Cache_Rule, header transform"]
  S1["CU-S1 Site repoint<br/>NAT run 2, open 72 h-14 d window"]
  A5["CU-A5 Legacy final lockdown<br/>NAT run 3"]
  A6["CU-A6 Legacy_State_Bucket retention<br/>(S3 Lifecycle, task 19.1)"]
  P0 --> P11 --> A1 --> A2 --> C1 --> BP --> R8 --> A3 --> MIG --> A4 --> C2A --> C2 --> C3 --> S1 --> A5
  A5 -.->|"follow-up after the sequence"| A6
```

| Step | Kind | Repository and paths | Content | Gate that must pass before the next step |
| --- | --- | --- | --- | --- |
| P0 | Phase 0 (AWS CLI, owner) | none | Owner-confirmed `config.env`; Requirement 1 interim lockdown, Requirement 2 deletions, first Negative_Access_Test | R1.6 passed at all three verification points; R2.3 record for five keys; NAT `post-phase0` exit 0 (R16.4); Owner_Access_Check `archive` exit 0 (A-14) |
| P1-1 | Operator procedure | none | R15.27 Free-plan verification; R15.18 state-bucket hardening; AWS_Stack creation with imported S3 state; R15.10 role bootstrap; integrations attached | Every R15.27 capability available (R16.6 step 1) |
| CU-A1 | Change_Unit | AmplifyAppResume `tf-files/` | R16.7 contents (provider pin, lock file, `acl_value`/`public-read`/inline `acl` removed, `moved` block with interim policy declaration, `backend` removed) | AWS_Stack plan 0/0/0 (R16.7) |
| CU-A2 | Change_Unit | AmplifyAppResume `tf-files/` | `import` blocks and declarations: Legacy PAB, Legacy ACL `private`, both roles and inline policies | AWS_Stack plan 0 add / 0 change / 0 destroy with imports (R16.5, R13.4) |
| P1-4 | Operator procedure + CU-C1 | Terraform-CF-WAF | Token and context first, then Cloudflare_Stack creation with empty Spacelift-managed state and the dependency (DV-1); CU-C1 removes `cloud` block and the auto-apply workflow and adds one `import` block for the geo-block ruleset | Cloudflare_Stack plan 1 to import, 0 to add, 0 to change, 0 to destroy (R16.8, R15.30) |
| P1-5 | Operator procedure (+ CU-G1, open item A-2) | AmplifyAppResume `.github/workflows/tf-gate.yml`; GitHub settings | Branch protection on both branches; R15.25 test pull requests | R15.23 and R15.24 rules read back on both branches |
| CU-G2 | Change_Unit (corrective, R16.16) | AmplifyAppResume `.github/workflows/tf-gate.yml` only | Accept the AWS_Stack check only from the Spacelift app (ID 1021393); drop the commit-status fallback and `statuses: read` (DV-4) | `tf-gate` success on its own pull request; no AWS_Stack run for the merge commit |
| CU-G3 | Change_Unit (corrective, R16.16) | AmplifyAppResume `.github/workflows/tf-gate.yml` only | Also accept `neutral` with title "Plan contains no changes" from the Spacelift app (DV-6) | `tf-gate` success on its own pull request; the R15.25 `tf-files/` test pull request becomes mergeable after its zero-change Proposed_Run |
| CU-R8 | Change_Unit (corrective, R16.16) | AmplifyAppResume repository-root `amplify.yml` (Site build configuration; no `tf-files/` change) | Amplify build copies `index.html`, `minimalist-sample.html`, `css/`, `js/` into `dist/` and publishes only `dist/`; backend phase unchanged (DV-7) | Amplify job on the merge commit SUCCEED; the 8 Site files return 200 with git bytes on both domains; `/README.md`, `/amplify/team-provider-info.json`, `/amplify.yml`, `/tf-files/*` return 404 |
| CU-A3 | Change_Unit | AmplifyAppResume `tf-files/` | Content_Bucket, Log_Bucket and their configurations, both with a `DenyInsecureTransport` policy statement; the Content_Bucket policy is deny-only until CU-A4 (DV-8) | R3.3, R3.7, R3.8; plan 15 to add |
| P2-2 | Operator procedure | none | Three uploads and the Canary_Object (R4) | R4.6, R4.7 per object; canary `text/plain` |
| CU-A4 | Change_Unit | AmplifyAppResume `tf-files/` + `.github/workflows/delivery-checks.yml` | Allow and `NotResource` Deny statements and preconditions added to the existing Content_Bucket policy, allowlist and document JSON files, Range_Drift_Workflow and Synthetic_Check | R5.8, R5.9, R5.13; R11.17, R11.18; plan 0 to add, 1 to change, 0 to destroy |
| CU-C2a | Change_Unit (corrective, R16.16) | Terraform-CF-WAF `dns_acm_validation.tf` | One `cloudflare_record` (ACM DNS validation CNAME, DNS only) for the customer origin certificate (DV-11) | Plan 1 to add, 0 to change, 0 to destroy; ACM certificate ISSUED; Amplify domain switched to it; R6.15 re-run passes |
| CU-C2 | Change_Unit | Terraform-CF-WAF | `cloudflare_zone_settings_override` alone; prepared after R6.14 and R6.15 pass (R16.11) | `www` 200; neither `www` nor apex returns 526 |
| CU-C3 | Change_Unit | Terraform-CF-WAF | `field` record, Cloud_Connector_Rule, Cache_Rule, response-header transform | R5.14 purge-and-retrieve; R6.6 |
| CU-S1 | Change_Unit | AmplifyAppResume Site files only | Seven URL replacements in `index.html` | R7.5, R7.7, R7.8; NAT `post-repoint` exit 0 |
| CU-A5 | Change_Unit | AmplifyAppResume `tf-files/` | Remove interim policy; Legacy PAB 4×`true` | R8.3; NAT `post-lockdown` exit 0. Sequence complete |
| CU-A6 | Change_Unit (follow-up, task 19.1; after the sequence) | AmplifyAppResume `tf-files/s3_state_retention.tf`, `tf-files/spacelift-iam.json` | Import the Legacy_State_Bucket bucket, PAB, versioning, and SSE; add its lifecycle configuration; `managed_buckets` gains `crgomez.com-state` (role change out of band first, D-4) | Plan 4 to import, 1 to add, 0 to change, 0 to destroy, no IAM change; lifecycle read-back; R15.19 completion check (zero versions and zero delete markers) closes task 19.1 |

### Spacelift run flow with dependencies and confirmation

Both stacks have autodeploy off, and Cloudflare_Stack depends on AWS_Stack with no output references.

```mermaid
sequenceDiagram
  participant O as Operator
  participant G as GitHub
  participant A as AWS_Stack
  participant C as Cloudflare_Stack
  O->>G: open PR touching tf-files/
  G->>A: PR event → Proposed_Run (Plan_Role)
  A-->>G: check run spacelift/<aws-stack>
  G-->>G: tf-gate polls and mirrors that result
  O->>G: merge
  G->>A: push to master → Tracked_Run (Plan_Role)
  A->>C: dependency queues a Cloudflare tracked run at main HEAD
  A-->>O: plan has changes → Unconfirmed
  O->>A: review plan, Confirm
  A->>A: Apply (Apply_Role)
  A->>C: upstream finished → dependent run starts (plan at main HEAD)
  C-->>O: zero delta → Finished, non-zero → Unconfirmed
  O->>C: Discard unless the delta is expected and reviewed
```

The actual operator flow follows from those mechanics:

1. A merge to `master` that touches `tf-files/` yields two runs: the AWS tracked run, which the Operator confirms, and a Cloudflare tracked run, which normally plans zero changes and finishes on its own.
2. If the Operator discards the AWS run, the documentation does not say what happens to the queued dependent run. The Operator cancels it if it remains queued.
3. A merge to `main` in `Terraform-CF-WAF` triggers only Cloudflare_Stack. The dependency does not make a Cloudflare change wait for any AWS run. **Cross-repository ordering in Requirement 16 criterion 9 is enforced by the step gates, not by the dependency.** The dependency adds a Cloudflare re-plan after each AWS apply, which surfaces Cloudflare drift. See open item A-10.
4. A tracked run with no changes is a no-op and never reaches apply. Whether Spacelift counts an import-only or move-only plan as a change was not documented, so the design kept a fallback: "Trigger with force apply", "This run only", which applies a zero-delta run ([stack dependencies, force apply](https://docs.spacelift.io/concepts/stack/stack-dependencies)). Observed in Phase 1 (risk R-7, resolved): Spacelift counts both as changes. The CU-A1 tracked run (one move) and the CU-A2 and CU-C1 tracked runs (imports only) each stopped in Unconfirmed and applied after confirmation, so no force apply was needed.
5. Spacelift keeps a run's saved workspace for seven days and discards an unconfirmed run after seven days without a change ([plan and apply consistency](https://support.spacelift.io/articles/8339918388-plan-and-apply-consistency-in-spacelift)). The Operator confirms each tracked run within seven days of its creation; every Phase 1 and Phase 2 tracked run was confirmed within minutes. A halted sequence (Requirement 16 criterion 15) reviews any open runs at each 14-day review.
6. The dependency queues a Cloudflare_Stack tracked run for every AWS_Stack tracked run, including a manually triggered run with no changes, even though the dependency has no references and `triggerAlways` is `false` (RL-DRIFT-001). Each such run planned zero changes and finished without confirmation.
7. A tracked run posts a separate check run named `spacelift/<stack>/tracked` on the commit it ran. That check is not required and gates nothing; branch protection requires only the Proposed_Run check `spacelift/<stack>`.

### Recorded decisions and statements

These are the statements the requirements delegate to the design document.

**Cloud Connector precedence (Requirement 6 criterion 3).** Cloud Connector rules are evaluated last in the request workflow. When a Cloud Connector rule matches and another rule in the zone has changed the same setting, including the `Host` header, the Cloud Connector rule takes precedence ([Cloud Connector](https://developers.cloudflare.com/rules/cloud-connector/)). No other rule in this zone changes `Host` for `field.crgomez.com`.

**WAF boundaries (Requirement 12 criteria 1, 6, 7).**

- A Published_Document at a public URL can be retrieved by any caller the Edge admits. WAF rules at the Edge filter callers; they do not limit which objects can be retrieved. The only controls that limit which Content_Bucket objects are anonymously retrievable are the explicit Published_Document key list and the Cloudflare_Range_Allowlist `aws:SourceIp` condition in the Content_Bucket policy (Requirement 5).
- While no skip rule is in effect, the geo-block rule denies Published_Document downloads to callers whose requests geolocate to `CN`, `IR`, `RU`, `BY`, `KP`, `AF`, `VE`, or `JM`, including a caller whose request leaves a VPN endpoint in one of those countries. Such a caller receives the Cloudflare block response page (HTTP 403), not a timeout, a connection failure, or a zero-length download.
- A caller located in one of those countries retrieves a Published_Document successfully whenever the request leaves a VPN endpoint outside them. The geo-block rule is therefore a caller filter and not an access control over Published_Document content.

**Geo-block decision (Requirement 12 criterion 4), closed.** Keep the existing zone-level `http_request_firewall_custom` geo-block rule with no skip rule for Published_Document paths. Owner's reason: no legitimate traffic is expected from the eight listed countries. Resulting behavior: Terraform_Cloudflare declares no skip rule, and the geo-block rule applies to every request to Delivery_Host, Published_Document downloads included. Because custom rules run before the cache phase, a cached copy is never served to a blocked caller (Requirement 12 criteria 2 and 3). Bot-management and AI-agent readability are deferred to future work and are not part of this decision.

**Deployed geo-block state (Requirement 12 criterion 8).** Rule action `block`; country list `CN IR RU BY KP AF VE JM`; no Published_Document skip rule. Each later apply to that ruleset is compared against this line and the [Run Log](#appendix-a-run-log) entry type RL-GEO is filled in.

**Compatibility-loss acceptance (Requirement 8 criterion 6).** Pre-recorded for owner sign-off before CU-A5 merges: every previously published `https://s3.us-west-2.amazonaws.com/crgomez.com/...` URL returns HTTP 403 permanently after the final lockdown. The affected consumers are search-engine crawlers, web archives, visitor bookmarks, and cached social-media previews. The Operator has confirmed that no direct link to an Unreferenced_Object was shared. Sign-off is recorded as Run Log entry RL-ACCEPT.

**Residual disclosure (Requirement 6 criterion 11).** The S3 `403` XML body served through Delivery_Host carries `RequestId` and `HostId`. The header transform cannot remove body content, and Custom Error Rules are not on the Free plan. Observed at RL-DELIVERY-001: successful responses also carry `x-amz-version-id` and `x-amz-server-side-encryption`, and the bucket-root 403 carries `x-amz-bucket-region`; none is in the strip list or a gate item, and stripping them is optional follow-up DV-16 item 1.

**Per-path analytics (Requirement 10 criteria 7 and 8).** Checked 2026-12-10 (RL-ANALYTICS-001): on the Free plan, the dashboard's Logs → HTTP requests view lists individual requests with host and path and can be filtered to `field.crgomez.com`, so per-path request counts for Delivery_Host are available and the criterion 8 limitation statement is not needed. The view counts every request to a path, including 403s, the HTTP-to-HTTPS redirect, and Operator test traffic, so download counts are taken as status 200 GETs outside recorded test times. Maximum range, retention, and sampling on Free were not verified.

### Design-level risks

**R-1: the SSL/TLS mode change is zone-wide.** `cloudflare_zone_settings_override` has no per-hostname scope. `www.crgomez.com` and the apex are both proxied to Amplify's CloudFront distribution (the apex `302` carries `x-amz-cf-id`). Under Full (strict), a certificate problem on that origin shows as HTTP 526 for the whole site. Controls:

1. Before CU-C2 merges, record the dashboard mode and the `ssl_automatic_mode` value (Requirement 6 criterion 14, Run Log RL-SSL).
2. Verify the CloudFront origin certificate for both `www.crgomez.com` and `crgomez.com` with SNI set to each name (Requirement 6 criterion 15; commands in [SSL pre-checks](#ssl-pre-checks-and-526-rollback-requirement-6-criteria-14-16)).
3. CU-C2 contains only the settings resource (Requirement 6 criterion 7).
4. If HTTP 526 appears, revert CU-C2. Destroying the resource restores the captured `initial_settings` for `ssl` and `ssl_automatic_mode`. Because the revert goes through a pull request and a confirmed run, the Operator also sets the recorded mode in the dashboard for immediate effect; the revert's apply then converges on the same value (Requirement 6 criterion 16). After a rollback to `ssl_automatic_mode = auto`, Cloudflare's scanner may raise the mode again by itself; it never lowers it.
5. An alternative not adopted: a configuration rule can set the mode for `field.crgomez.com` only ([encryption modes](https://developers.cloudflare.com/ssl/origin-configuration/ssl-modes/)). Cloud Connector's documentation keys HTTPS behavior on the zone mode, so the per-hostname rule is unverified for this path and would need a requirements change.
6. Observed at control 2 (task 12.3, DV-11): the origin served an Amplify-managed certificate that had expired in 2021, because its validation record was missing from the Cloudflare zone and Amplify could not renew it. The zone ran on Full, which does not validate the origin certificate, so the site worked; Full (strict) would have returned 526 for both names. The origin now uses a customer ACM certificate validated by the CU-C2a record. That certificate renews only while the record stays in public DNS as DNS only and the certificate stays attached to the Amplify domain (Requirement 6 criterion 17).

**R-2: Cloud Connector is labelled Beta in its page title and GA in its availability table.** The delivery path depends on it. Cloudflare also says the bucket must be publicly accessible; the key-scoped, IP-conditioned policy is the restriction Cloudflare's providers page itself suggests, and S3 evaluates it as non-public (finding 15). Acceptance evidence is the Requirement 6 criterion 6 verification and the Synthetic_Check. Fallbacks if the feature is withdrawn or changes behavior: an Enterprise plan for the Origin Rules Host override (Requirement resolved decision 5), or a Worker that fetches the S3 object by subrequest (all plans; adds code and a deploy surface).

**R-3: dependency and confirmation gaps.** Covered in [Spacelift run flow](#spacelift-run-flow-with-dependencies-and-confirmation). The dependency does not order cross-repository changes; step gates do.

**R-4: the public repository and Proposed_Runs.** A Proposed_Run executes repository code (providers, `external` data sources, hooks) with Plan_Role credentials. Controls: fork pull requests trigger no run by default and no push policy exists to override that; only collaborators can push branches; `feature:ignore_runtime_config` stops a branch from changing runtime settings; "Enable local preview" stays off; Plan_Role holds no write, permissions-management, or tagging action. Plan output stays in Spacelift run logs. Labels `feature:disable_pr_comments` and `feature:disable_pr_delta_comments` stop PR comments, and `ghenv:-` stops GitHub Deployments (DOC-1 printed this label as `ghenv: -`; the live label on both stacks has no space). Spacelift's check-run summary text is not documented; on the first test pull request the Operator records what the check run shows (Run Log RL-BP) and confirms that it contains no plan body. Observed: a zero-change plan's summary is the stack link and "No Changes" (RL-BP-001); a plan with changes shows the counts, for example "15 to add, 0 to change, 0 to destroy", and the resource addresses, with no attribute value or plan body (CU-A3, CU-A4, CU-A5, CU-C2a, CU-C2, CU-C3). Spacelift posted no PR comment, review, or GitHub Deployment on any pull request.

**R-5: CloudTrail evidence expires.** Event History keeps management events for 90 days. The Requirement 15 criterion 29 query output is saved to Operator Records within that window. Every capture was saved on the day of the apply: CU-A3 (window expires 2027-03-02), CU-A5 (expires 2027-03-16), and CU-A6 (expires 2027-03-20).

**R-6: Terraform 1.5.7 cap.** Features after 1.5 (`removed`, `for_each` in `import`, `terraform test`) are unavailable. The design uses none of them.

**R-7: no-op classification of import and move plans (resolved).** See item 4 of the run flow. Spacelift treats move-only and import-only plans as changes, so the force-apply fallback was not used.

**R-8: Amplify publishes repository files (closed by CU-R8).** Without an `amplify.yml`, the console buildSpec published the whole checkout except dot-files, so `README.md`, `amplify/team-provider-info.json`, and the files under `tf-files/` were served with HTTP 200. The DOC-1 text said "at least one file under `tf-files/`"; the Phase 2 pre-work probe found all six non-dot `tf-files/` files served. CU-R8 adds `amplify.yml`, which publishes only the Site files from `dist/`. Other paths return 404 through the `/<*>` 404-200 rule. Residual risk: a new Site file must be added to the `amplify.yml` copy commands or it is not published; the build fails if a listed file is missing. Amplify's console build settings apply only when the repository has no `amplify.yml` ([build settings](https://docs.aws.amazon.com/amplify/hosting/userguide/build-settings.html)).

**R-9: allowlist lag.** If Cloudflare adds a range, fetches from it receive 403 until a Change_Unit lands (Requirement 5 criterion 10). Detection: Range_Drift_Workflow daily and the Synthetic_Check daily.

**R-10: branch protection on the private repository** needs a paid GitHub plan (open item A-3). Resolved: the owner upgraded the account to GitHub Pro on 2026-11-23T07:15:44Z (task 4.1), so branch protection is available on `Terraform-CF-WAF` and Requirement 15 criterion 23 applies to both repositories as written.

**R-11: the owner is an administrator.** Classic branch protection does not bind administrators unless "Do not allow bypassing the above settings" is enabled. It is enabled on both branches.

**R-12: state divergence during migration.** Between the state snapshot and the merge that removes the old apply path, an apply through the old path would fork the state. Controls as designed: the Terraform Cloud workspace is locked when its state is pulled (earlier than Requirement 15 criterion 22 requires, which that criterion does not forbid); nobody runs `terraform` against the S3 backend after the snapshot; the merge commit of CU-C1 deletes the workflow file, so GitHub does not run it for that push. As run (DV-1): the Terraform Cloud UI was unavailable, so the `Terraform` apply workflow in `crgomez/Terraform-CF-WAF` was disabled on 2026-11-28 after confirming no run was queued or in progress, which stops the only path that applied through the workspace. No Terraform Cloud state was pulled; Cloudflare_Stack state was rebuilt by import, so there was no snapshot to diverge from.

**R-13: the required `tf-gate` check trusts any GitHub Actions run named `tf-gate`.** Branch protection on `master` requires a check named `tf-gate` from GitHub Actions (app ID 15368). It does not pin the workflow file. `pull_request` workflows run from the pull request's merge ref, so a pull request can edit `.github/workflows/tf-gate.yml`, or add another workflow with a job named `tf-gate`, and that job's check run satisfies the required check. Two controls cover this. Only the owner can push to the repository (sole collaborator `crgomez`, admin), so same-repository pull requests come from the owner. Workflow runs from every fork pull request by an outside collaborator wait for the owner's approval (fork pull request approval policy `all_external_contributors`, set 2026-11-30, DV-5). The owner must not approve a fork workflow run for a pull request that changes anything under `.github/`. A merged `tf-files/` change still needs a confirmed tracked run, because AWS_Stack has autodeploy off. Recorded as optional follow-up DV-16 item 3.

## Components and Interfaces

### Repository A layout: `crgomez/AmplifyAppResume`

| File | Introduced or changed by | Purpose |
| --- | --- | --- |
| `tf-files/main.tf` | CU-A1 | `terraform` block with `required_providers` (`aws ~> 6.0`), provider with `allowed_account_ids = [var.aws_account_id]`; `backend` block and the `aws_caller_identity` data source removed |
| `tf-files/.terraform.lock.hcl` | CU-A1 | Provider lock (Requirement 13 criterion 1) |
| `tf-files/var.tf` | CU-A1, CU-A2, CU-A3 | Variables; `aws_account_id` added and `acl_value` removed in CU-A1 |
| `tf-files/spacelift-iam.json` | CU-A2, CU-A6 (`managed_buckets` gains `crgomez.com-state`) | Single source for the integration-role names, bucket list, and action lists, read by `iam_spacelift.tf` and by the Operator renderer `render-iam.py` |
| `tf-files/s3.tf` | CU-A1 (moved block, interim policy), CU-A2 (PAB, ACL), CU-A5 (final) | Legacy_Bucket |
| `tf-files/iam_spacelift.tf` | CU-A2 | Plan_Role and Apply_Role with inline policies |
| `tf-files/imports.tf` | CU-A2 | `import` blocks. Left in place afterwards; they are idempotent once the resources are in state |
| `tf-files/s3_content.tf` | CU-A3 (bucket, configuration, deny-only policy), CU-A4 (policy Allow and `NotResource` Deny statements and preconditions) | Content_Bucket |
| `tf-files/s3_logs.tf` | CU-A3 | Log_Bucket, its policy (log delivery and `DenyInsecureTransport`), lifecycle, logging target |
| `tf-files/s3_state_retention.tf` | CU-A6 | Legacy_State_Bucket: `import` blocks and declarations for the bucket, PAB, versioning, and SSE; the lifecycle configuration that implements R15.19; the commented `rollback/` retention pattern |
| `tf-files/published-documents.json` | CU-A4; later publishes | Published_Document list with media type, `Cache-Control`, disposition, size |
| `tf-files/cloudflare-ipv4.json` | CU-A4; later range Change_Units | Cloudflare_Range_Allowlist |
| `.github/workflows/delivery-checks.yml` | CU-A4 | Range_Drift_Workflow and Synthetic_Check |
| `.github/workflows/tf-gate.yml` | CU-G1 (open item A-2), CU-G2, CU-G3 | Required status for `master` pull requests |
| `amplify.yml` | CU-R8 | Amplify build settings: publish only the eight Site files from `dist/` (risk R-8) |
| `index.html` | CU-S1 | Seven URL replacements |

### Terraform_AWS by Change_Unit

#### CU-A1: state migration (Requirement 16 criterion 7)

`main.tf` after CU-A1:

```hcl
# Maintainer: Carlos R Gomez
# Project: document delivery for crgomez.com (Terraform_AWS, applied by AWS_Stack)

terraform {
  required_version = ">= 1.5.7"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0" # Requirement 13 criterion 1
    }
  }
  # No backend block: Spacelift-managed state (Requirement 15 criterion 15)
}

provider "aws" {
  region              = var.aws_region
  allowed_account_ids = [var.aws_account_id] # O-13: refuses to plan or apply against any other account
}
```

The previous `data "aws_caller_identity" "current"` is removed: every account-bearing value now comes from `var.aws_account_id`, and `allowed_account_ids` already checks the live caller account, so the data source adds nothing. Removing a data source produces no plan change.

`var.tf` after CU-A1 (the `acl_value` variable and every `public-read` value are gone, Requirement 13 criterion 5):

```hcl
variable "aws_account_id" {
  description = "Target AWS account. AWS_Stack: non-secret env var TF_VAR_aws_account_id. Local: EXPECTED_ACCOUNT_ID from ~/crgomez-ops/config.env."
  type        = string
  # No default (O-13).
  validation {
    condition     = can(regex("^[0-9]{12}$", var.aws_account_id))
    error_message = "aws_account_id must be exactly 12 digits."
  }
}

variable "aws_region" {
  type    = string
  default = "us-west-2"
}

variable "bucket_name" {
  description = "Legacy_Bucket name."
  type        = string
  default     = "crgomez.com"
}
```

`s3.tf` after CU-A1. The inline `acl` is removed; because `acl` is Optional and Computed, removing it produces no diff (finding 16). The `moved` block re-addresses the existing policy resource, and the declaration now renders the Phase 0 interim policy that AWS already holds, so the plan reports no change and never re-applies the public policy (Requirement 13 criterion 12):

```hcl
resource "aws_s3_bucket" "crgomez_imgs" {
  bucket = var.bucket_name
}

resource "aws_s3_bucket_versioning" "versioning_control" {
  bucket = aws_s3_bucket.crgomez_imgs.id
  versioning_configuration {
    status = "Enabled"
  }
}

# Requirement 13 criterion 12: equivalent declarative construct for removing the
# legacy public policy from management (removed blocks need Terraform 1.7).
moved {
  from = aws_s3_bucket_policy.crgomez_policy
  to   = aws_s3_bucket_policy.legacy_interim
}

resource "aws_s3_bucket_policy" "legacy_interim" {
  bucket = aws_s3_bucket.crgomez_imgs.id
  policy = data.aws_iam_policy_document.legacy_interim.json
}

data "aws_iam_policy_document" "legacy_interim" {
  statement {
    sid     = "InterimRetainedObjectsRead" # Requirement 1 criterion 3
    effect  = "Allow"
    actions = ["s3:GetObject"]
    resources = [
      "${aws_s3_bucket.crgomez_imgs.arn}/crgomez-security-engineer.pdf",
      "${aws_s3_bucket.crgomez_imgs.arn}/hero-banner.png",
      "${aws_s3_bucket.crgomez_imgs.arn}/amplify.png",
    ]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
  }
}
```

The Phase 0 policy JSON is the exact rendering of this data source, so the post-refresh comparison is equal.

Two diffs could appear in the CU-A1 Proposed_Run that are state-only artifacts of the provider jump to v6 (for example `force_destroy` gaining a default). Any such diff fails the zero-change gate. Resolution under Requirement 15 criterion 17: keep the S3 backend authoritative; run `terraform apply -refresh-only` locally against the S3 backend with the new provider and owner credentials, with `TF_VAR_aws_account_id` exported from `EXPECTED_ACCOUNT_ID` in `~/crgomez-ops/config.env`, to upgrade the stored state; re-snapshot; re-create AWS_Stack with the new snapshot; re-run the proposed plan. Record the event as Run Log RL-HALT if it pauses the sequence.

#### CU-A2: imports (Requirement 16 criterion 5, Requirement 13 criterion 4)

Added to `s3.tf`:

```hcl
# Requirement 1 criterion 2 (interim values). CU-A5 sets all four to true.
resource "aws_s3_bucket_public_access_block" "legacy" {
  bucket                  = aws_s3_bucket.crgomez_imgs.id
  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = false
  restrict_public_buckets = false
}

# Requirement 13 criterion 3: standalone ACL resource
resource "aws_s3_bucket_acl" "legacy" {
  bucket = aws_s3_bucket.crgomez_imgs.id
  acl    = "private"
}
```

and to `aws_s3_bucket_policy.legacy_interim`:

```hcl
  # Ordering for a CU-A5 revert (Requirement 8 criterion 5): the PAB update to
  # false must finish before PutBucketPolicy re-applies the interim grant.
  depends_on = [aws_s3_bucket_public_access_block.legacy]
```

`imports.tf`:

```hcl
import {
  to = aws_s3_bucket_public_access_block.legacy
  id = "crgomez.com"
}

import {
  to = aws_s3_bucket_acl.legacy
  id = "crgomez.com,private"
}

import {
  to = aws_iam_role.spacelift_plan
  id = "spacelift-crgomez-plan"
}

import {
  to = aws_iam_role.spacelift_apply
  id = "spacelift-crgomez-apply"
}

import {
  to = aws_iam_role_policy.spacelift_plan
  id = "spacelift-crgomez-plan:terraform-aws-plan"
}

import {
  to = aws_iam_role_policy.spacelift_apply
  id = "spacelift-crgomez-apply:terraform-aws-apply"
}
```

The interim policy needs no `import` block because CU-A1's `moved` block already put it under management (open item A-1).

`iam_spacelift.tf` (Requirement 15 criteria 6 through 11). Spacelift's AWS principal and the External IDs are stack environment variables, not literals, so they never enter the public repository. Role names, policy names, the bucket list, and every action list come from `tf-files/spacelift-iam.json` ([Data Models](#tf-filesspacelift-iamjson)), which the Operator renderer `render-iam.py` also reads when task 7.6 produces the bootstrap documents:

```hcl
variable "spacelift_aws_account_id" {
  description = "Spacelift's AWS principal account, as shown on the Spacelift integration screen. It differs between spacelift.io and us.spacelift.io tenants. Set as non-secret AWS_Stack env var TF_VAR_spacelift_aws_account_id."
  type        = string
  # No default (O-13).
  validation {
    condition     = can(regex("^[0-9]{12}$", var.spacelift_aws_account_id))
    error_message = "spacelift_aws_account_id must be exactly 12 digits."
  }
}

variable "spacelift_plan_external_id" {
  description = "Set as AWS_Stack env var TF_VAR_spacelift_plan_external_id (secret). Not committed."
  type        = string
  sensitive   = true
}

variable "spacelift_apply_external_id" {
  description = "Set as AWS_Stack env var TF_VAR_spacelift_apply_external_id (secret). Not committed."
  type        = string
  sensitive   = true
}

locals {
  spacelift_iam = jsondecode(file("${path.module}/spacelift-iam.json")) # shared with render-iam.py

  managed_bucket_arns     = [for b in local.spacelift_iam.managed_buckets : "arn:aws:s3:::${b}"]
  s3_bucket_read_actions  = local.spacelift_iam.s3_bucket_read_actions # provider refresh calls
  s3_bucket_write_actions = local.spacelift_iam.s3_bucket_write_actions

  integration_role_arns = [
    for r in [local.spacelift_iam.plan_role, local.spacelift_iam.apply_role] :
    "arn:aws:iam::${var.aws_account_id}:role/${r}"
  ]
}

data "aws_iam_policy_document" "spacelift_plan_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${var.spacelift_aws_account_id}:root"]
    }
    condition {
      test     = "StringEquals"
      variable = "sts:ExternalId"
      values   = [var.spacelift_plan_external_id] # <account>@<plan-integration>@<aws-stack>@read
    }
  }
}

data "aws_iam_policy_document" "spacelift_apply_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${var.spacelift_aws_account_id}:root"]
    }
    condition {
      test     = "StringEquals"
      variable = "sts:ExternalId"
      values   = [var.spacelift_apply_external_id] # <account>@<apply-integration>@<aws-stack>@write
    }
  }
}

resource "aws_iam_role" "spacelift_plan" {
  name                 = local.spacelift_iam.plan_role
  assume_role_policy   = data.aws_iam_policy_document.spacelift_plan_trust.json
  max_session_duration = 3600
}

resource "aws_iam_role" "spacelift_apply" {
  name                 = local.spacelift_iam.apply_role
  assume_role_policy   = data.aws_iam_policy_document.spacelift_apply_trust.json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "spacelift_plan" {
  statement {
    sid       = "S3BucketRead" # Requirement 15 criterion 8: Read and List levels only
    actions   = local.s3_bucket_read_actions
    resources = local.managed_bucket_arns
  }
  statement {
    sid       = "IntegrationRoleRead"
    actions   = local.spacelift_iam.iam_read_actions
    resources = local.integration_role_arns
  }
}

data "aws_iam_policy_document" "spacelift_apply" {
  statement {
    sid       = "S3BucketConfiguration" # Requirement 15 criterion 9: bucket ARNs only, no object ARN, no iam:*
    actions   = concat(local.s3_bucket_read_actions, local.s3_bucket_write_actions)
    resources = local.managed_bucket_arns
  }
}

resource "aws_iam_role_policy" "spacelift_plan" {
  name   = local.spacelift_iam.plan_policy_name
  role   = aws_iam_role.spacelift_plan.id
  policy = data.aws_iam_policy_document.spacelift_plan.json
}

resource "aws_iam_role_policy" "spacelift_apply" {
  name   = local.spacelift_iam.apply_policy_name
  role   = aws_iam_role.spacelift_apply.id
  policy = data.aws_iam_policy_document.spacelift_apply.json
}
```

Both External ID variables are `sensitive` (Greptile P2 on PR #13). `aws_iam_policy_document` drops the sensitive mark, so a first revision also wrapped each `assume_role_policy` in `sensitive()`. Against the imported, unmarked roles that planned a sensitivity-only in-place update of both roles, which Requirement 15 criterion 11 would have required to be applied out of band, so the wrap was reverted before merge and the CU-A2 plan stayed zero-change. Spacelift already masks write-only values in run logs. Re-adding the wrap is an optional follow-up (DV-16), applied out of band under criterion 11 if adopted.

`s3:GetBucketTagging` is a Read-level action, and `s3:ListBucket` is List-level, so Plan_Role holds no Write, Permissions management, or Tagging action. Apply_Role has no `s3:DeleteBucket`, so an accidental destroy of a bucket fails at the API. The action list comes from the provider's refresh calls (finding 16 source); if the first Proposed_Run reports `AccessDenied` on a further Read-level action, it is added to `spacelift-iam.json` in a Change_Unit applied out of band under Requirement 15 criterion 11. The `import` block IDs in `imports.tf` stay literal role and policy names, because Terraform 1.5 accepts only literal strings there.

**How the bootstrap documents match the imports (task 7.6).** The roles are created by AWS CLI before AWS_Stack can manage them, so the CLI documents must render the same policy as the Terraform declarations or CU-A2 shows a diff. Both are generated mechanically from one source: `iam_spacelift.tf` reads `spacelift-iam.json`, and `~/crgomez-ops/iam/render-iam.py` reads the same file from the `cu-a2-imports` worktree and writes the four documents. Neither side is translated by hand. The two renderers can differ in statement key order and in action ordering inside a statement; the `aws` provider compares `assume_role_policy` and `aws_iam_role_policy.policy` as policy documents and suppresses diffs between equivalent documents, so those differences produce no plan change. The CU-A2 zero-change plan remains the gate.

`~/crgomez-ops/iam/render-iam.py` (Operator workstation, not committed; output stays in Operator Records):

```python
#!/usr/bin/env python3
"""Render the integration-role documents from tf-files/spacelift-iam.json (the source iam_spacelift.tf reads)."""
import argparse, json, os, re, sys

ap = argparse.ArgumentParser()
ap.add_argument("--repo", required=True, help="cu-a2-imports worktree")
ap.add_argument("--account-id", required=True, help="EXPECTED_ACCOUNT_ID from config.env")
ap.add_argument("--spacelift-principal-file", required=True, help="records/spacelift-principal.txt")
ap.add_argument("--external-ids-file", required=True, help="records/spacelift-external-ids.txt: plan=<id> and apply=<id>")
ap.add_argument("--out", required=True)
a = ap.parse_args()

spacelift = open(a.spacelift_principal_file).read().strip()
for v in (a.account_id, spacelift):
    if not re.fullmatch(r"[0-9]{12}", v):
        sys.exit("account IDs must be exactly 12 digits")
ext = dict(l.strip().split("=", 1) for l in open(a.external_ids_file) if "=" in l)
if not ext.get("plan") or not ext.get("apply"):
    sys.exit("external IDs file needs non-empty plan= and apply= lines")

src = json.load(open(os.path.join(a.repo, "tf-files/spacelift-iam.json")))
buckets = [f"arn:aws:s3:::{b}" for b in src["managed_buckets"]]
roles = [f"arn:aws:iam::{a.account_id}:role/{r}" for r in (src["plan_role"], src["apply_role"])]

def trust(external_id):
    return {"Version": "2012-10-17", "Statement": [{
        "Effect": "Allow", "Action": "sts:AssumeRole",
        "Principal": {"AWS": f"arn:aws:iam::{spacelift}:root"},
        "Condition": {"StringEquals": {"sts:ExternalId": external_id}}}]}

docs = {
    "plan-trust.json": trust(ext["plan"]),
    "apply-trust.json": trust(ext["apply"]),
    "plan-policy.json": {"Version": "2012-10-17", "Statement": [
        {"Sid": "S3BucketRead", "Effect": "Allow", "Action": src["s3_bucket_read_actions"], "Resource": buckets},
        {"Sid": "IntegrationRoleRead", "Effect": "Allow", "Action": src["iam_read_actions"], "Resource": roles}]},
    "apply-policy.json": {"Version": "2012-10-17", "Statement": [
        {"Sid": "S3BucketConfiguration", "Effect": "Allow",
         "Action": src["s3_bucket_read_actions"] + src["s3_bucket_write_actions"], "Resource": buckets}]},
}
os.umask(0o077)
for name, doc in docs.items():
    with open(os.path.join(a.out, name), "w") as f:
        json.dump(doc, f, indent=2)
print("wrote", ", ".join(docs), "for roles", src["plan_role"], src["apply_role"])
```

#### CU-A3: Content_Bucket and Log_Bucket (Requirement 3)

`var.tf` additions: `content_bucket_name` (default `crgomez-content`) and `log_bucket_name` (default `crgomez-content-logs`). If `crgomez-content` is taken (Requirement 3 criterion 11), the replacement name changes these defaults, `managed_buckets` in `tf-files/spacelift-iam.json`, the Cloudflare `origin_host`, and the Negative_Access_Test constant in one coordinated change; the IAM role policy change goes out of band under Requirement 15 criterion 11.

`s3_content.tf` (CU-A3 portion):

```hcl
resource "aws_s3_bucket" "content" {
  bucket = var.content_bucket_name # Requirement 3 criterion 1
}

resource "aws_s3_bucket_ownership_controls" "content" {
  bucket = aws_s3_bucket.content.id
  rule {
    object_ownership = "BucketOwnerEnforced" # Requirement 3 criterion 2
  }
}

resource "aws_s3_bucket_public_access_block" "content" {
  bucket                  = aws_s3_bucket.content.id # Requirement 3 criterion 3: lifetime, no exception path
  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "content" {
  bucket = aws_s3_bucket.content.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "content" {
  bucket = aws_s3_bucket.content.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256" # Requirement 3 criterion 5
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "content" {
  bucket     = aws_s3_bucket.content.id
  depends_on = [aws_s3_bucket_versioning.content]
  rule {
    id     = "noncurrent-365d-keep-5" # Requirement 3 criterion 4
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days           = 365
      newer_noncurrent_versions = 5
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 7 # O-10
    }
  }
}

resource "aws_s3_bucket_logging" "content" {
  bucket        = aws_s3_bucket.content.id # Requirement 3 criterion 7
  target_bucket = aws_s3_bucket.logs.id
  target_prefix = "${var.content_bucket_name}/"
  depends_on    = [aws_s3_bucket_policy.logs]
}

# Requirement 5 criterion 20 (DV-8): CU-A3 creates the Content_Bucket policy with the
# TLS deny only. CU-A4 adds the Allow and NotResource Deny statements and the preconditions.
resource "aws_s3_bucket_policy" "content" {
  bucket     = aws_s3_bucket.content.id
  policy     = data.aws_iam_policy_document.content.json
  depends_on = [aws_s3_bucket_public_access_block.content]
}

data "aws_iam_policy_document" "content" {
  statement {
    sid       = "DenyInsecureTransport" # Owner decision 2026-12-02 (Greptile PR #20 P2)
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.content.arn, "${aws_s3_bucket.content.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}
```

A deny-only policy grants nothing, so S3 does not evaluate it as public and accepts it while `BlockPublicPolicy` is `true` ([policy status](https://docs.aws.amazon.com/AmazonS3/latest/userguide/access-control-block-public-access.html#access-control-block-public-access-policy-status)). checkov `CKV_AWS_70` skips Deny statements, so it does not fire on the CU-A3 policy.

`s3_logs.tf`:

```hcl
locals {
  log_prefix = "${var.content_bucket_name}/"
}

resource "aws_s3_bucket" "logs" {
  bucket = var.log_bucket_name # Requirement 3 criterion 6
}

resource "aws_s3_bucket_ownership_controls" "logs" {
  bucket = aws_s3_bucket.logs.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "logs" {
  bucket                  = aws_s3_bucket.logs.id
  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "logs" {
  bucket = aws_s3_bucket.logs.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "logs" {
  bucket = aws_s3_bucket.logs.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_policy" "logs" {
  bucket     = aws_s3_bucket.logs.id # Requirement 3 criterion 9
  policy     = data.aws_iam_policy_document.logs.json
  depends_on = [aws_s3_bucket_public_access_block.logs]
}

data "aws_iam_policy_document" "logs" {
  statement {
    sid       = "S3ServerAccessLogsFromContentBucket"
    effect    = "Allow"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.logs.arn}/${local.log_prefix}*"]
    principals {
      type        = "Service"
      identifiers = ["logging.s3.amazonaws.com"]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = [aws_s3_bucket.content.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [var.aws_account_id]
    }
  }
  statement {
    sid       = "DenyInsecureTransport" # Owner decision 2026-12-02 (Greptile PR #20 P2)
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.logs.arn, "${aws_s3_bucket.logs.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

# Requirement 3 criterion 10. S3 does not accept Days and ExpiredObjectDeleteMarker
# in one Expiration element, so the delete-marker cleanup is a second rule.
resource "aws_s3_bucket_lifecycle_configuration" "logs" {
  bucket     = aws_s3_bucket.logs.id
  depends_on = [aws_s3_bucket_versioning.logs]

  rule {
    id     = "content-logs-expire-90d"
    status = "Enabled"
    filter {
      prefix = local.log_prefix
    }
    expiration {
      days = 90
    }
    noncurrent_version_expiration {
      noncurrent_days = 7
    }
  }

  rule {
    id     = "content-logs-expired-delete-markers"
    status = "Enabled"
    filter {
      prefix = local.log_prefix
    }
    expiration {
      expired_object_delete_marker = true
    }
  }

  rule {
    id     = "abort-incomplete-multipart-7d" # O-10; checkov CKV_AWS_300 requires a bucket-wide rule
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}
```

The `DenyInsecureTransport` statements follow the AWS pattern for refusing plain HTTP ([bucket policy examples](https://docs.aws.amazon.com/AmazonS3/latest/userguide/example-bucket-policies.html#example-bucket-policies-HTTP-HTTPS), Security Hub control [S3.5](https://docs.aws.amazon.com/securityhub/latest/userguide/s3-controls.html#s3-5)); `aws:SecureTransport` is always present in the request context. S3 asks that Deny statements not block log delivery ([enable server access logging](https://docs.aws.amazon.com/AmazonS3/latest/userguide/enable-server-access-logging.html)). AWS's own generated bucket policy for Systems Manager combines the same unscoped Deny with an Allow for `logging.s3.amazonaws.com` ([remediate S3 bucket policies](https://docs.aws.amazon.com/systems-manager/latest/userguide/remediate-s3-bucket-policies.html)), so no service-principal exclusion was added. Observed: log objects were delivered under the prefix (RL-LOGS-001), and the 313 records show Cloudflare origin fetches arriving over TLS 1.3.

Terraform writes no objects. The Operator reads the Content_Bucket PAB back and confirms all four flags are `true` before the first upload in P2-2 (Requirement 3 criterion 3). Observed CU-A3 plan: 15 to add, 0 to change, 0 to destroy.

#### CU-A4: Content_Bucket policy statements (Requirement 5)

CU-A4 updates `aws_s3_bucket_policy.content`, which CU-A3 created with the `DenyInsecureTransport` statement only (DV-8). It adds the `locals` block, the lifecycle preconditions on the resource, and the Allow and `NotResource` Deny statements to the data source, which keeps `DenyInsecureTransport` as its third statement. Expected and observed plan: 0 to add, 1 to change (the policy, in place), 0 to destroy.

`s3_content.tf` after CU-A4 (the policy resource and its data source replace the CU-A3 versions above; the merged file on `master` matches this block apart from a two-line comment on the resource):

```hcl
locals {
  published     = jsondecode(file("${path.module}/published-documents.json"))
  published_key = [for d in local.published.documents : d.key]
  published_arn = [for k in local.published_key : "${aws_s3_bucket.content.arn}/${k}"]
  cf_ipv4       = jsondecode(file("${path.module}/cloudflare-ipv4.json")).prefixes # Requirement 5 criterion 4
}

resource "aws_s3_bucket_policy" "content" {
  bucket     = aws_s3_bucket.content.id
  policy     = data.aws_iam_policy_document.content.json
  depends_on = [aws_s3_bucket_public_access_block.content]

  lifecycle {
    precondition {
      condition     = length(local.published_key) >= 1 && length(local.published_key) <= 50
      error_message = "Requirement 5.1: the Published_Document list must hold 1 to 50 keys."
    }
    precondition {
      condition = alltrue([for k in local.published_key :
      can(regex("^(docs|img)/[a-z0-9-]+(/[a-z0-9-]+)*\\.[a-z0-9]+$", k)) && length(k) <= 128])
      error_message = "Requirements 5.1 and 14.4: keys follow Document_Path_Shape and contain no wildcard."
    }
    precondition {
      condition     = length(distinct(local.published_key)) == length(local.published_key)
      error_message = "Requirement 5.13: duplicate Published_Document key."
    }
    precondition {
      condition     = !contains(local.published_key, "docs/access-canary.txt")
      error_message = "Requirement 4.11: the Canary_Object must never be a Published_Document."
    }
    precondition {
      condition = length(local.cf_ipv4) > 0 && alltrue([for p in local.cf_ipv4 :
      can(cidrnetmask(p)) && try(tonumber(split("/", p)[1]) >= 8, false)])
      error_message = "Requirements 5.3 and 5.11: every allowlist entry is an IPv4 CIDR no broader than /8."
    }
    # Requirement 5 criterion 13, checked on the rendered JSON as well as by construction.
    # Deferred to apply while the bucket ARN is unknown (first plan only).
    # The Deny filter selects Deny statements that carry NotResource, so DenyInsecureTransport
    # (a Deny with Resource) is ignored; with no NotResource Deny the set is empty and the check fails.
    precondition {
      condition = try(
        toset(flatten([for s in jsondecode(data.aws_iam_policy_document.content.json).Statement : s.Resource if s.Effect == "Allow"])) == toset(local.published_arn) &&
        toset(flatten([for s in jsondecode(data.aws_iam_policy_document.content.json).Statement : s.NotResource if s.Effect == "Deny" && can(s.NotResource)])) == toset(local.published_arn),
      false)
      error_message = "Requirement 5.13: the Allow resource set and the Deny NotResource set must both equal the Published_Document key ARNs."
    }
  }
}

data "aws_iam_policy_document" "content" {
  statement {
    sid       = "PublishedDocumentsViaCloudflare" # Requirement 5 criteria 1-3
    effect    = "Allow"
    actions   = ["s3:GetObject"]
    resources = local.published_arn
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "IpAddress"
      variable = "aws:SourceIp"
      values   = local.cf_ipv4
    }
  }

  statement {
    sid           = "DenyAnonymousReadOfUnpublished" # Requirement 5 criterion 7
    effect        = "Deny"
    actions       = ["s3:GetObject", "s3:GetObjectVersion"]
    not_resources = local.published_arn # identical list by construction (Requirement 5 criterion 13)
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:PrincipalType"
      values   = ["Anonymous"]
    }
  }

  statement {
    sid       = "DenyInsecureTransport" # Owner decision 2026-12-02 (Greptile PR #20 P2)
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.content.arn, "${aws_s3_bucket.content.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}
```

Both statements read `local.published_arn`, so the Allow list and the `NotResource` list cannot differ, and adding a key changes the rendered policy in exactly two places (Requirement 14 criterion 3). The keys regex enforces the character rules of Requirement 14 criterion 4; the "no version number, date, or source filename" rule is a review item because a regular expression cannot express it reliably. The `/8` precondition fails the plan before S3 would reject the apply; S3's rejection under `BlockPublicPolicy` stays as the backstop (Requirement 5 criterion 11).

The last precondition checks Requirement 5 criterion 13 on the rendered JSON as well as by construction. Its Deny filter selects only Deny statements that carry `NotResource` (`can(s.NotResource)`). `DenyInsecureTransport` is a Deny with `Resource` and no `NotResource`, so a filter on `Effect` alone would read a missing attribute, `try()` would return `false`, and the apply would fail; with no `NotResource` Deny at all the selected set is empty and the check still fails closed. A filter on the Sid would also work but ties the check to a label. A local simulation confirmed the new expression is true with the three statements and false without the `NotResource` Deny. Because CU-A3 had already created the bucket, the bucket ARN was known at plan time and the preconditions ran during the plan.

#### CU-A5: final lockdown (Requirement 8, Requirement 13 criterion 3)

Changes to `s3.tf`: delete `aws_s3_bucket_policy.legacy_interim`, its data source, and the `moved` block; set all four PAB flags to `true`. `aws_s3_bucket_acl.legacy` stays `private`. Expected plan: 1 to destroy (the policy), 1 to change (the PAB). After CU-A5, Terraform_AWS contains no bucket policy resource targeting Legacy_Bucket.

```hcl
resource "aws_s3_bucket_public_access_block" "legacy" {
  bucket                  = aws_s3_bucket.crgomez_imgs.id
  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
}
```

#### CU-A6: Legacy_State_Bucket retention by S3 Lifecycle (Requirement 15 criterion 19)

Task 19.1 runs as this Change_Unit instead of a manual delete (owner decision 2026-12-16; CU-A6 approved as drafted 2026-12-20, decisions D-4, D-5, and DV-17). It adds `tf-files/s3_state_retention.tf` and appends `crgomez.com-state` to `managed_buckets` in `tf-files/spacelift-iam.json`. Expected and observed plan: 4 to import, 1 to add, 0 to change, 0 to destroy, with no change to the role policies (PR #25).

- **Imports.** The bucket, its Public_Access_Block, versioning, and encryption are imported with zero changes, as hardened under R15.18 in task 7.2. Declaring the bucket without the other three makes trivy report `AWS-0086`, `AWS-0087`, `AWS-0091`, `AWS-0093`, and `AWS-0094` from the required-zero list, plus `AWS-0090`, so all four are imported. `prevent_destroy` keeps the bucket. Requirement 13 criterion 4 is treated as not binding here (see [Close-out decisions](#close-out-decisions-and-deviations-doc-3)), so the imports and the new lifecycle resource ship together.
- **Roles.** `managed_buckets` drives both role policies, so the bucket must be listed for AWS_Stack to plan and apply it. Apply_Role holds no `iam:*` action, so the role change was applied out of band first (R15.11, D-4), and the CU-A6 runs planned no IAM change.
- **Rules.** `expire-legacy-state` adds a delete marker on 2026-12-29 (the first midnight UTC after the 30-day trigger) and permanently deletes each noncurrent version one day after it becomes noncurrent. `cleanup-legacy-state-marker` removes the final delete marker once it is the only version left, because S3 does not accept `Date` and `ExpiredObjectDeleteMarker` in one `Expiration` element. `abort-incomplete-multipart-7d` is the bucket-wide rule checkov `CKV_AWS_300` needs (O-10). The date must be written as `2026-12-29T00:00:00Z` (research finding 17). Because a noncurrent rule has no date, the four older versions qualified as soon as the rule took effect (DV-17).
- **Timing.** S3 Lifecycle actions are asynchronous, and AWS documents a possible delay between the eligibility date and the removal ([expiring objects](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-expire-general-considerations.html)). Expected: the four older noncurrent versions go within about two days of the apply; the delete marker on the current version appears on or after 2026-12-29; that version and then the marker are removed after it, typically by 2026-12-31 to 2027-01-02. After the apply, `head-object` on the key reports the expiry date 2026-12-29 and rule ID `expire-legacy-state`.
- **Completion check.** `list-object-versions --bucket crgomez.com-state --prefix crgomez/terraform.tfstate` reports 0 versions and 0 delete markers (Operator script `~/crgomez-ops/phase2/131-state-retention-check.sh`, read-only, exit 0 only when done). That result closes task 19.1. The bucket itself stays.
- **Rollback.** None in S3: versions that Lifecycle has deleted cannot be recovered; the current version stays in Operator Records. To stop the expiry before it runs, use a forward Change_Unit that sets `status = "Disabled"` on `expire-legacy-state`, merged and confirmed before 2026-12-29 to keep the current version.
- **Never plain-revert a Change_Unit that adds `import` blocks after it is applied.** The revert removes the resources from configuration while they stay in state, so the next plan destroys them: here it would suspend versioning, delete the Public_Access_Block and the encryption configuration, and attempt to delete the bucket. Roll such a Change_Unit back forward, as above.

`tf-files/s3_state_retention.tf` as merged (PR #25, merge commit e0e59748):

```hcl
# CU-A6: Legacy_State_Bucket retention (Requirement 15 criterion 19, task 19.1).
# Owner decision 2026-12-16: task 19.1 runs as S3 Lifecycle rules applied through the normal
# Change_Unit process (PR, AWS_Stack Proposed_Run, owner-confirmed Tracked_Run) instead of a
# manual delete. The bucket stays (R15.19); only crgomez/terraform.tfstate and its versions go.
# Rollback: none in S3. records/aws.tfstate (serial 4, the current version) stays the snapshot.
#
# Deviation from task 19.1 (owner accepted 2026-12-16; proposed DV-17): NoncurrentVersionExpiration
# has no Date element, so the four older noncurrent versions (noncurrent since 2022) qualify as soon
# as the rule takes effect, not on 2026-12-29. The current version (the snapshotted serial 4)
# is kept until the date. There is no deviation if this configuration is applied on or after
# 2026-12-28T19:45:00Z (records/state-migration-verified.txt + 30 days).
#
# The bucket and its existing PAB, versioning, and encryption settings are imported with zero
# changes (Requirement 13 criterion 4). Declaring the bucket without them makes trivy report
# AWS-0086/0087/0091/0093/0094 (Requirement 13 criterion 6 required-zero list) and AWS-0090.
# Import IDs are literal strings because Terraform 1.5 accepts nothing else here; the bucket name
# must also be in managed_buckets in spacelift-iam.json (Plan_Role and Apply_Role resources).
import {
  to = aws_s3_bucket.legacy_state
  id = "crgomez.com-state"
}
import {
  to = aws_s3_bucket_public_access_block.legacy_state
  id = "crgomez.com-state"
}
import {
  to = aws_s3_bucket_versioning.legacy_state
  id = "crgomez.com-state"
}
import {
  to = aws_s3_bucket_server_side_encryption_configuration.legacy_state
  id = "crgomez.com-state"
}
resource "aws_s3_bucket" "legacy_state" {
  bucket = "crgomez.com-state" # Legacy_State_Bucket
  lifecycle {
    prevent_destroy = true # R15.19: the bucket itself stays
  }
}
# Values as read back on 2026-12-20 (R15.18 hardening, task 7.2).
resource "aws_s3_bucket_public_access_block" "legacy_state" {
  bucket                  = aws_s3_bucket.legacy_state.id
  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
}
resource "aws_s3_bucket_versioning" "legacy_state" {
  bucket = aws_s3_bucket.legacy_state.id
  versioning_configuration {
    status = "Enabled"
  }
}
resource "aws_s3_bucket_server_side_encryption_configuration" "legacy_state" {
  bucket = aws_s3_bucket.legacy_state.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}
# S3 accepts one lifecycle configuration per bucket; this resource owns all of it.
# The bucket had no lifecycle configuration before CU-A6 (NoSuchLifecycleConfiguration, 2026-12-20).
resource "aws_s3_bucket_lifecycle_configuration" "legacy_state" {
  bucket     = aws_s3_bucket.legacy_state.id
  depends_on = [aws_s3_bucket_versioning.legacy_state]
  # R15.19 / task 19.1. The filter is a key prefix: it also matches longer keys such as
  # crgomez/terraform.tfstate.backup. On 2026-12-20 the bucket held only this one key.
  # Date must be midnight UTC; 2026-12-29 is the first midnight after the 30-day trigger.
  # On the date S3 adds a delete marker; the version it covers becomes noncurrent and is
  # removed one day later. A date-based action keeps applying after the date while the rule
  # is Enabled, so anything written later under this prefix is expired too.
  rule {
    id     = "expire-legacy-state"
    status = "Enabled"
    filter {
      prefix = "crgomez/terraform.tfstate"
    }
    expiration {
      date = "2026-12-29T00:00:00Z"
    }
    noncurrent_version_expiration {
      noncurrent_days = 1
    }
  }
  # S3 does not accept Date and ExpiredObjectDeleteMarker in one Expiration element, so the
  # final delete marker (once it is the only version left) is removed by a second rule.
  rule {
    id     = "cleanup-legacy-state-marker"
    status = "Enabled"
    filter {
      prefix = "crgomez/terraform.tfstate"
    }
    expiration {
      expired_object_delete_marker = true
    }
  }
  rule {
    id     = "abort-incomplete-multipart-7d" # O-10; checkov CKV_AWS_300 requires a bucket-wide rule
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}
# Reusable pattern: rollback/ prefix retention (owner decision 2026-12-16). Not applied to any
# bucket yet. Because a bucket has exactly one lifecycle configuration, the pattern is a pair of
# rule blocks added to that bucket's existing aws_s3_bucket_lifecycle_configuration, not a
# separate resource or module (a second configuration resource would overwrite the first).
# Requires versioning on the bucket; keep the bucket-wide abort-incomplete-multipart-7d rule.
#
#   rule {
#     id     = "rollback-retain-30d"
#     status = "Enabled"
#     filter {
#       prefix = "rollback/" # trailing slash: matches rollback/... only
#     }
#     expiration {
#       days = 30 # current version gets a delete marker 30 days after it was written
#     }
#     noncurrent_version_expiration {
#       noncurrent_days = 1 # then permanently deleted 1 day later
#     }
#   }
#   rule {
#     id     = "rollback-expired-delete-markers"
#     status = "Enabled"
#     filter {
#       prefix = "rollback/"
#     }
#     expiration {
#       expired_object_delete_marker = true
#     }
#   }
#
# The bucket must be in managed_buckets (spacelift-iam.json) for AWS_Stack to plan and apply it.
```

**Standard lifecycle pattern for rollback copies.** The commented `rollback/` rule pair at the end of the file (30 days, then the noncurrent version one day later, then the expired delete marker) is the standard pattern for rollback copies kept in a versioned bucket. A bucket has exactly one lifecycle configuration, so the pattern is added as two rule blocks to that bucket's existing `aws_s3_bucket_lifecycle_configuration`, not as a separate resource or module; the bucket keeps its bucket-wide abort rule and must be in `managed_buckets`. The pattern is not applied to any bucket.

### Rendered policies

Rendered with Terraform 1.5.7 and `aws` 6.73.0 from the declarations above. `<ACCOUNT_ID>` stands for `var.aws_account_id` (`EXPECTED_ACCOUNT_ID` in `config.env`), and `<SPACELIFT_AWS_ACCOUNT_ID>` for `var.spacelift_aws_account_id`, read from the Spacelift integration screen.

Content_Bucket policy after CU-A4, 3 keys and 15 prefixes. Before CU-A4 the policy held only the third statement (CU-A3):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "PublishedDocumentsViaCloudflare",
      "Effect": "Allow",
      "Action": "s3:GetObject",
      "Resource": [
        "arn:aws:s3:::crgomez-content/img/hero-banner.png",
        "arn:aws:s3:::crgomez-content/img/favicon.png",
        "arn:aws:s3:::crgomez-content/docs/resume.pdf"
      ],
      "Principal": "*",
      "Condition": {
        "IpAddress": {
          "aws:SourceIp": [
            "103.21.244.0/22", "103.22.200.0/22", "103.31.4.0/22", "104.16.0.0/13",
            "104.24.0.0/14", "108.162.192.0/18", "131.0.72.0/22", "141.101.64.0/18",
            "162.158.0.0/15", "172.64.0.0/13", "173.245.48.0/20", "188.114.96.0/20",
            "190.93.240.0/20", "197.234.240.0/22", "198.41.128.0/17"
          ]
        }
      }
    },
    {
      "Sid": "DenyAnonymousReadOfUnpublished",
      "Effect": "Deny",
      "Action": ["s3:GetObjectVersion", "s3:GetObject"],
      "NotResource": [
        "arn:aws:s3:::crgomez-content/img/hero-banner.png",
        "arn:aws:s3:::crgomez-content/img/favicon.png",
        "arn:aws:s3:::crgomez-content/docs/resume.pdf"
      ],
      "Principal": "*",
      "Condition": { "StringEquals": { "aws:PrincipalType": "Anonymous" } }
    },
    {
      "Sid": "DenyInsecureTransport",
      "Effect": "Deny",
      "Principal": "*",
      "Action": "s3:*",
      "Resource": [
        "arn:aws:s3:::crgomez-content",
        "arn:aws:s3:::crgomez-content/*"
      ],
      "Condition": { "Bool": { "aws:SecureTransport": "false" } }
    }
  ]
}
```

The live policy read back after the CU-A4 apply equals the planned document (canonical JSON SHA-256 recorded in Operator Records; RL-CUA4-003).

How each request type is decided:

| Request | Matching statement | Result |
| --- | --- | --- |
| Anonymous `GetObject` on a published key from a Cloudflare IPv4 address | Allow | 200 |
| Same, from any other address or through a VPC endpoint (no `aws:SourceIp`) | none | 403 implicit deny (Requirement 5 criterion 5) |
| Anonymous `GetObject` or `GetObjectVersion` on any other key, including the Canary_Object | Deny | 403 explicit deny (Requirement 5 criterion 6) |
| Anonymous version-specific read of a published key | none (`GetObjectVersion` never allowed) | 403 (Requirement 5 criterion 6) |
| Anonymous `ListBucket` or `ListBucketVersions` | none | 403 |
| Owner CLI or owner-signed presigned URL for the Canary_Object | Deny does not apply (`aws:PrincipalType` is `User` or `AssumedRole`); IAM allows | 200 (Requirement 11 criteria 17 and 18) |
| Any request over plain HTTP (`aws:SecureTransport` false), from any principal | DenyInsecureTransport | 403 explicit deny (Requirement 5 criterion 20) |

Legacy_Bucket interim policy (Phase 0 applies this exact document; CU-A1 declares it):

```json
{"Version":"2012-10-17","Statement":[{"Sid":"InterimRetainedObjectsRead","Effect":"Allow","Action":"s3:GetObject","Resource":["arn:aws:s3:::crgomez.com/hero-banner.png","arn:aws:s3:::crgomez.com/crgomez-security-engineer.pdf","arn:aws:s3:::crgomez.com/amplify.png"],"Principal":"*"}]}
```

Log_Bucket policy:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "S3ServerAccessLogsFromContentBucket",
      "Effect": "Allow",
      "Action": "s3:PutObject",
      "Resource": "arn:aws:s3:::crgomez-content-logs/crgomez-content/*",
      "Principal": { "Service": "logging.s3.amazonaws.com" },
      "Condition": {
        "ArnLike": { "aws:SourceArn": "arn:aws:s3:::crgomez-content" },
        "StringEquals": { "aws:SourceAccount": "<ACCOUNT_ID>" }
      }
    },
    {
      "Sid": "DenyInsecureTransport",
      "Effect": "Deny",
      "Principal": "*",
      "Action": "s3:*",
      "Resource": [
        "arn:aws:s3:::crgomez-content-logs",
        "arn:aws:s3:::crgomez-content-logs/*"
      ],
      "Condition": { "Bool": { "aws:SecureTransport": "false" } }
    }
  ]
}
```

Plan_Role and Apply_Role trust policy shape (Requirement 15 criterion 7). The External ID value is shown by Spacelift when the integration is attached and is kept in Spacelift and Operator Records only. The principal account is the one the Spacelift integration screen shows for this tenant (research finding 6):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": "sts:AssumeRole",
      "Principal": { "AWS": "arn:aws:iam::<SPACELIFT_AWS_ACCOUNT_ID>:root" },
      "Condition": { "StringEquals": { "sts:ExternalId": "<plan: …@read | apply: …@write>" } }
    }
  ]
}
```

### Repository B layout: `crgomez/Terraform-CF-WAF`

| File | Introduced or changed by | Purpose |
| --- | --- | --- |
| `cloudflare.tf` | CU-C1 | Provider, `required_version`, `required_providers` `>= 4.52, < 5.0`, `locals`; `cloud` block removed |
| `.terraform.lock.hcl` | CU-C1 | Provider lock |
| `imports.tf` | CU-C1 (DV-1) | One `import` block that adopts the existing geo-block ruleset into the empty Cloudflare_Stack state. Left in place afterwards; it is a no-op once the ruleset is in state |
| `cloudflare_ruleset.tf` | unchanged | Existing geo-block ruleset (Requirement 6 criterion 2) |
| `.github/workflows/terraform.yml` | disabled 2026-11-28 (DV-1), deleted by CU-C1 | Retires `terraform apply -auto-approve`, `actions/checkout@v3`, `hashicorp/setup-terraform@v1`, `TF_API_TOKEN` (Requirement 15 criterion 21) |
| `dns_acm_validation.tf` | CU-C2a (DV-11) | ACM DNS validation record for the Amplify origin certificate; must stay DNS only |
| `zone_ssl.tf` | CU-C2 | Zone SSL/TLS mode |
| `delivery.tf` | CU-C3 | `field` record, Cloud_Connector_Rule, Cache_Rule, header transform |

`var.tf` is gitignored and therefore absent from Spacelift's checkout. Before CU-C1, the Operator confirms that no `.tf` file references a variable declared only in `var.tf`; the two committed files reference none.

#### CU-C1: Cloudflare migration (Requirement 15 criteria 15, 16, 21)

```hcl
provider "cloudflare" {
  # Token from CLOUDFLARE_API_TOKEN in Spacelift_Context cloudflare-zone-token (Requirement 15 criterion 20)
}

terraform {
  required_version = ">= 1.5.7"
  required_providers {
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = ">= 4.52, < 5.0" # Requirement 6 criterion 2
    }
  }
  # No cloud block, no backend block (Requirement 15 criterion 15)
}

locals {
  zone_id        = "<ZONE_ID>"
  origin_host    = "crgomez-content.s3.us-west-2.amazonaws.com"
  host_predicate = "(http.host eq \"field.crgomez.com\")"
}
```

The provider constraint moves from `~> 4.0` to `>= 4.52, < 5.0`. If the Terraform Cloud state was written by a provider older than 4.52, the newer provider upgrades the stored schema on refresh; the zero-change gate (Requirement 16 criterion 8) still applies.

Terraform Cloud was unavailable at task 7.15 (DV-1), so Cloudflare_Stack started with empty state and CU-C1 adopts the one resource Terraform_Cloudflare declares with `imports.tf`:

```hcl
# Rebuilds Cloudflare_Stack state for the existing geo-block ruleset.
# The Terraform Cloud state for workspace terraform-cf-waf is unavailable, so the
# stack starts with empty state and adopts the live ruleset by import.
# ID format for cloudflare/cloudflare v4: zone/<zone_id>/<ruleset_id>.
import {
  to = cloudflare_ruleset.terraform_managed_resource_<RULESET_ID>
  id = "zone/<ZONE_ID>/<RULESET_ID>"
}
```

The ruleset ID is the suffix of the resource name that `cf-terraforming` generated when the ruleset was first exported (DV-2); it was not looked up through the API. The ID format comes from the v4.52.10 provider's `ImportState` and `docs/resources/ruleset.md`. The gate (Requirement 15 criterion 30) is 1 to import, 0 to add, 0 to change, 0 to destroy, for both the Proposed_Run and the tracked run, with no ruleset attribute diff. Observed: both met it, and a fresh tracked run afterwards reported no changes (RL-CUC1-001, RL-CUC1-003).

#### CU-C2a: ACM validation record for the origin certificate

Added under Requirement 16 criterion 16 after task 12.3 failed (DV-11). `dns_acm_validation.tf`:

```hcl
# ACM renews the certificate only while it is in use and this CNAME resolves publicly, so the
# record must stay, unchanged and DNS only (proxied = false). Deleting or proxying it stops renewal.
resource "cloudflare_record" "acm_validation_origin_cert" {
  zone_id = local.zone_id
  name    = "<ACM_VALIDATION_NAME>" # relative to crgomez.com, as ACM lists it
  type    = "CNAME"
  content = "<ACM_VALIDATION_TARGET>.acm-validations.aws"
  proxied = false
  ttl     = 1 # Auto
  comment = "ACM DNS validation for Amplify origin cert (CU-C2a); must stay DNS only"
}
```

The merged file carries the literal name and target that ACM issued for the certificate; they are kept out of this file with the certificate ARN. `crgomez.com` and `*.crgomez.com` share the one record. The old Amplify-managed validation record is deliberately not added. The `www` and apex records stay dashboard-managed and outside Terraform. Gate: plan 1 to add, 0 to change, 0 to destroy (no import), the tracked apply proves the token's DNS Edit group, and ACM reports the certificate ISSUED.

#### CU-C2: SSL/TLS mode alone (Requirement 6 criterion 7)

```hcl
resource "cloudflare_zone_settings_override" "zone" {
  zone_id = local.zone_id
  settings {
    ssl                = "strict"
    ssl_automatic_mode = "custom" # O-9
  }
}
```

On creation the resource records `initial_settings`. Reverting CU-C2 destroys the resource, which writes the recorded initial values back for `ssl` and `ssl_automatic_mode`. This is the rollback path in Requirement 6 criterion 16.

#### CU-C3: delivery path (Requirement 6 criteria 1, 2, 8, 9, 10)

```hcl
resource "cloudflare_record" "field" {
  zone_id = local.zone_id
  name    = "field"
  type    = "CNAME"
  content = local.origin_host # non-dualstack, IPv4-only endpoint (Requirement 5 criterion 12)
  proxied = true
  ttl     = 1 # automatic
}

# Manages the zone's entire Cloud Connector rule list (Requirement 6 criterion 12).
resource "cloudflare_cloud_connector_rules" "zone" {
  zone_id = local.zone_id
  rules {
    description = "field.crgomez.com to S3 crgomez-content"
    enabled     = true
    expression  = local.host_predicate
    provider    = "aws_s3"
    parameters {
      host = local.origin_host
    }
  }
}

# Manages the zone's entire http_request_cache_settings phase.
resource "cloudflare_ruleset" "cache_settings" {
  zone_id     = local.zone_id
  name        = "Cache rules"
  description = "Edge caching for field.crgomez.com"
  kind        = "zone"
  phase       = "http_request_cache_settings"

  rules {
    ref         = "field_cache"
    description = "field: 200 cached per origin Cache-Control; 4xx/5xx never stored"
    expression  = local.host_predicate
    action      = "set_cache_settings"
    enabled     = true
    action_parameters {
      cache = true
      edge_ttl {
        mode = "respect_origin"
        status_code_ttl {
          status_code_range {
            from = 400
            to   = 599
          }
          value = -1 # no-store; 0 would mean no-cache with revalidation
        }
      }
      browser_ttl {
        mode = "respect_origin"
      }
    }
  }
}

# Manages the zone's entire http_response_headers_transform phase.
resource "cloudflare_ruleset" "response_headers" {
  zone_id     = local.zone_id
  name        = "Response header transforms"
  description = "Strip S3 request identifiers on field.crgomez.com"
  kind        = "zone"
  phase       = "http_response_headers_transform"

  rules {
    ref         = "field_strip_amz"
    description = "Remove x-amz-id-2 and x-amz-request-id"
    expression  = local.host_predicate
    action      = "rewrite"
    enabled     = true
    action_parameters {
      headers { # the provider requires headers sorted by name
        name      = "x-amz-id-2"
        operation = "remove"
      }
      headers {
        name      = "x-amz-request-id"
        operation = "remove"
      }
    }
  }
}
```

No URL rewrite is needed: the Delivery_Host path and the bucket key are the same string. No `http_request_origin` ruleset is declared.

Before CU-C3 merges, the Operator lists what already exists in the three phases it takes over (Requirement 6 criteria 12 and 13), using a local read-only token or the dashboard:

```sh
Z=<ZONE_ID>
for p in http_request_cache_settings http_response_headers_transform; do
  curl -s -H "Authorization: Bearer $CF_READ_TOKEN" \
    "https://api.cloudflare.com/client/v4/zones/$Z/rulesets/phases/$p/entrypoint" \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); print(len((d.get("result") or {}).get("rules") or []), d.get("errors"))'
done
curl -s -H "Authorization: Bearer $CF_READ_TOKEN" \
  "https://api.cloudflare.com/client/v4/zones/$Z/cloud_connector/rules" \
  | python3 -c 'import json,sys; print(len(json.load(sys.stdin).get("result") or []))'
```

A "not found" error for an entrypoint or a count of 0 means the phase is empty. Any existing rule is either declared in CU-C3 or recorded for removal (Run Log RL-RULES).

As run (DV-12): no local read-only token existed, and a Spacelift task that would have run the inventory with the stack's token is unavailable on the Free tier, so the inventory came from the owner's dashboard check (Rules → Cache Rules, Transform Rules → Response Header, Cloud Connector): no rule in any of the three, and no `field` record in public DNS. The provider also guards part of this: creating a `cloudflare_ruleset` entrypoint that already holds rules fails with "A similar configuration with rules already exists", while an empty entrypoint is overwritten; `cloudflare_cloud_connector_rules` replaces the whole list without such a check.

Also before CU-C3 merges, the Operator confirms that the zone's Caching Level (dashboard Caching → Configuration) is **Standard**, not "Ignore Query String" or "No Query String". The Negative_Access_Test appends a unique `nat=<nonce>` query string to every Delivery_Host request and asserts `cf-cache-status` is not `HIT` (Requirement 11 criterion 12); under "Ignore Query String" the nonce would not change the cache key and that assertion would fail. The value is read only; it is not changed by this feature and is recorded in RL-RULES. The same value is readable through the API:

```sh
curl -s -H "Authorization: Bearer $CF_READ_TOKEN" \
  "https://api.cloudflare.com/client/v4/zones/$Z/settings/cache_level" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["value"])'   # aggressive = Standard
```

The API value `aggressive` is the dashboard's Standard; `basic` is "No Query String" and `simplified` is "Ignore Query String". Any value other than `aggressive` blocks the CU-C3 merge until the owner decides.

Changes that v5 would bring, for the later provider migration: `cloudflare_record` becomes `cloudflare_dns_record`; `cloudflare_zone_settings_override` is replaced by per-setting `cloudflare_zone_setting`; `rules` and nested blocks in `cloudflare_ruleset` and `cloudflare_cloud_connector_rules` become list attributes. The `< 5.0` bound keeps those changes out of this feature.

### Cloudflare API token

Scoped to the zone with the crgomez.com zone ID only, no account-level permission (Requirement 15 criterion 20). Group names as they appear in Cloudflare's permission reference; the Operator confirms each against the token-creation UI and records it (Run Log RL-TOKEN):

| Need | Permission group |
| --- | --- |
| `field` record | Zone · DNS · Write (UI shows "Edit") |
| SSL/TLS mode | Zone · Zone Settings · Edit |
| Existing geo-block ruleset | Zone · Zone WAF · Edit |
| Cache_Rule | Zone · Cache Rules · Edit |
| Header transform | Zone · Transform Rules · Edit |
| Cloud_Connector_Rule | Zone · Cloud Connector · Edit |
| Zone details read by `cloudflare_zone_settings_override` | Zone · Zone · Read (not in Requirement 15 criterion 20; open item A-4) |

### Spacelift configuration

Defined in the UI (O-1). Values are recorded here; identifiers that Spacelift generates (integration IDs, External IDs) are recorded in Operator Records only.

| Setting | AWS_Stack | Cloudflare_Stack |
| --- | --- | --- |
| Repository, branch | `crgomez/AmplifyAppResume`, `master` | `crgomez/Terraform-CF-WAF`, `main` |
| Project root | `tf-files/` | repository root |
| Project globs | none | none |
| Vendor, workflow tool, version | Terraform, Terraform FOSS, specific `1.5.7` | same |
| State | Spacelift-managed, imported at creation from `s3://crgomez.com-state/crgomez/terraform.tfstate` | Spacelift-managed; designed as imported at creation from Terraform Cloud workspace `terraform-cf-waf`; created empty and rebuilt by the CU-C1 `import` block because Terraform Cloud was unavailable (DV-1) |
| Autodeploy | off | off |
| Autoretry | off | off |
| Enable local preview | off | off |
| Well-known secret masking | on | on |
| Worker pool | public | public |
| Labels | `feature:ignore_runtime_config`, `feature:disable_pr_comments`, `feature:disable_pr_delta_comments`, `ghenv:-` (no space) | same |
| Deletion protection | on | on |
| Cloud integrations | `crgomez-aws-plan` → Plan_Role, attached **read** only; `crgomez-aws-apply` → Apply_Role, attached **write** only | none |
| Environment | `TF_VAR_aws_account_id` (plain, from `EXPECTED_ACCOUNT_ID`; set at stack creation); `TF_VAR_spacelift_aws_account_id` (plain, from the integration screen); `TF_VAR_spacelift_plan_external_id`, `TF_VAR_spacelift_apply_external_id` (secret) | none |
| Contexts | none | `cloudflare-zone-token`: secret `CLOUDFLARE_API_TOKEN`; attached to this stack only |
| Dependencies | none | depends on AWS_Stack, no references |
| Push and other policies | none (paid feature) | none |
| GitHub check names | Proposed_Run `spacelift/crgomez-aws`; tracked run `spacelift/crgomez-aws/tracked` | `spacelift/crgomez-cloudflare`; `spacelift/crgomez-cloudflare/tracked` |

GitHub integration: the Spacelift GitHub App (`us-spacelift-io`, app ID 1021393) installed on the two repositories only; the private `Terraform-CF-WAF` had to be added to the installation before the stack could be created. VCS checks are `INDIVIDUAL` (one check run per stack) and both VCS check options, "Create check on failures only" and "Skip unchanged stacks", stay off; either would remove the check run that `tf-gate` and the `main` branch protection wait for. The tenant is US-hosted (`us.spacelift.io`), which fixes the AWS principal account read in task 7.5 (research finding 6).

Deletion protection is on for both stacks. A stack rollback that deletes the stack first turns deletion protection off, then deletes the stack.

Operator use of `spacectl` (1.30.0): it authenticates through a named local profile for the tenant endpoint; a profile whose session has expired answers "unauthorized" until the owner logs in again. Read-only checks use `spacectl api` with a GraphQL query file or `spacectl stack resources list` and `spacectl stack logs`. A fresh tracked run on a chosen commit is `spacectl stack deploy --id <stack> --sha <commit>`; it never confirms a run. `spacectl stack logs` can write the complete log and then not return, so it runs under a timeout.

### Branch protection and the tf-gate workflow

Configuration (Requirement 15 criteria 23 and 24):

| Branch | Require PR | Approvals | Required checks | Bypass |
| --- | --- | --- | --- | --- |
| `master` in AmplifyAppResume | yes | 0 (sole owner cannot approve own PR) | `tf-gate` from GitHub Actions (app ID 15368) | "Do not allow bypassing the above settings" on; force push and deletion blocked |
| `main` in Terraform-CF-WAF | yes | 0 | `spacelift/crgomez-cloudflare` from the Spacelift app (app ID 1021393); every file is under its project root, so every PR gets a Proposed_Run | same |

As configured (RL-BP-MASTER-001, RL-BP-CF-001, RL-BP-CF-002), both branches also require signed commits, resolved conversations, and an up-to-date branch (`strict`). Strict mode means a pull request updated with `master` gets a new head commit, which re-runs `tf-gate` and, for a `tf-files/` pull request, a new Proposed_Run. Both rules are classic branch protection; neither repository has a ruleset.

`tf-gate` mechanism, chosen under Requirement 15 criterion 24: Spacelift posts no status for a pull request it ignores (finding 2), so a required Spacelift check would block every Site-only pull request. The gate job runs on every pull request to `master`. It passes at once when no changed file is under `tf-files/`; otherwise it waits for the AWS_Stack check from the Spacelift app on the head commit and passes when that check reports success, or neutral with title "Plan contains no changes"; any other result fails. It uses no third-party action. The workflow below is the one on `master` after CU-G1, CU-G2, and CU-G3 (DV-3, DV-4, DV-6).

`.github/workflows/tf-gate.yml`:

```yaml
name: tf-gate
on:
  pull_request:
    branches: [master]
    types: [opened, synchronize, reopened, edited]   # edited: a PR retargeted to master
permissions: {}
jobs:
  tf-gate:
    runs-on: ubuntu-24.04
    timeout-minutes: 45
    permissions:
      pull-requests: read
      checks: read
    env:
      GH_TOKEN: ${{ github.token }}
      REPO: ${{ github.repository }}
      PR: ${{ github.event.pull_request.number }}
      SHA: ${{ github.event.pull_request.head.sha }}
      CHECK: ${{ vars.SPACELIFT_AWS_CHECK_NAME }}   # recorded from the first tf-files/ test PR
      SPACELIFT_APP_ID: "1021393"   # GitHub App us-spacelift-io (Spacelift); read from check run 141109190872 on PR #13 head 9094187
      SPACELIFT_NOCHANGE_TITLE: "Plan contains no changes"   # Spacelift's title for a zero-change plan (conclusion neutral); read from check run 141642125386 on PR #17 head c8674d3
    steps:
      - name: Require AWS_Stack Proposed_Run success when tf-files/ changes
        run: |
          set -euo pipefail
          # Capture first: a failing gh call fails the job instead of passing the gate.
          expected=$(gh api "repos/$REPO/pulls/$PR" --jq '.changed_files')
          listing=$(gh api --paginate "repos/$REPO/pulls/$PR/files")
          count=$(jq -s '[.[][]] | length' <<< "$listing")
          # The files endpoint lists at most 3000 files, so a truncated list could hide tf-files/ changes.
          case "$expected" in
            ''|*[!0-9]*) echo "changed_files is not a number: '$expected'"; exit 1 ;;
          esac
          if [ "$expected" -ge 3000 ]; then
            echo "PR changes $expected files; the files API lists at most 3000, so tf-files/ changes cannot be ruled out."; exit 1
          fi
          if [ "$count" -ne "$expected" ]; then
            echo "Files API returned $count files but the PR reports $expected changed files; re-run the job."; exit 1
          fi
          files=$(jq -rs '.[][] | .filename, (.previous_filename // empty)' <<< "$listing")
          rc=0; grep -q '^tf-files/' <<< "$files" || rc=$?
          case "$rc" in
            0) ;;
            1) echo "No file under tf-files/; no AWS_Stack status required."; exit 0 ;;
            *) echo "grep failed with status $rc"; exit 1 ;;
          esac
          test -n "$CHECK"
          nochange=$(jq -rn --arg t "$SPACELIFT_NOCHANGE_TITLE" '$t | tojson')   # JSON-quoted, like the title field below
          for i in $(seq 1 85); do
            # Newest check run for the named check from the Spacelift app (a re-run creates a new id).
            # Any workflow, including one in a fork PR, can give a job the name in CHECK; only the app ID ties the run to Spacelift.
            # Commit statuses are not read: they cannot be tied to an app, and Spacelift posts check runs here.
            # status:conclusion:title, all from that one check run; the title is JSON-quoted (null when absent).
            run=$(gh api --paginate "repos/$REPO/commits/$SHA/check-runs" \
              | jq -rs --arg c "$CHECK" --argjson app "$SPACELIFT_APP_ID" \
                '[.[].check_runs[] | select(.name == $c and .app.id == $app)] | if length == 0 then "" else (max_by(.id) | "\(.status):\(.conclusion // ""):\(.output.title | tojson)") end')
            case "$run" in
              completed:success:*) echo "AWS_Stack Proposed_Run succeeded"; exit 0 ;;
              "completed:neutral:$nochange") echo "AWS_Stack Proposed_Run succeeded with a zero-change plan (conclusion neutral, title $nochange)"; exit 0 ;;
              completed:*) r=${run#completed:}; echo "AWS_Stack Proposed_Run concluded ${r%%:*}, title ${r#*:}"; exit 1 ;;   # failure, cancelled, timed_out, action_required, skipped, stale, or neutral with another or no title
            esac
            sleep 30
          done
          echo "Timed out waiting for $CHECK from app $SPACELIFT_APP_ID"; exit 1
```

The file list includes each renamed file's `previous_filename` as well as its `filename`, so a rename out of `tf-files/` still requires an AWS_Stack plan; GitHub reports the new path in `filename` and the old path only in `previous_filename`. Deletions need no extra field, because a removed file keeps its path in `filename`.

The gate fails closed. Every `gh api` result is captured before it is tested, so a failed call fails the job rather than letting `!` turn a broken pipeline into a pass. The pull request files endpoint returns at most 3,000 files, even with `--paginate`, so a larger pull request could hide a `tf-files/` change and pass. The gate therefore reads `changed_files` from `pulls/{n}` at run time (not from the event payload, which can be stale after later pushes) and fails when that value is not a number, is 3,000 or more, or differs from the number of file entries returned. A mismatch caused by a push during the run fails that run; the push's own `synchronize` run decides the result. The file list is fetched once and both the count and the names are read from that one response with `jq -s`, which accepts the merged array that `gh --paginate` prints as well as concatenated pages. The file test reads a here-string, so `grep -q` closing early cannot raise SIGPIPE in an upstream `gh` process. Check runs are parsed with `jq --arg` and `--argjson`, which keeps the check name and app ID out of the filter text, and `max_by(.id)` picks the newest run after a re-run.

The gate accepts the AWS_Stack check only from check runs created by the Spacelift GitHub App (`us-spacelift-io`, app ID 1021393, hard-coded in the job `env:`). A check name proves nothing: any workflow, including one added by a fork pull request, can name a job `spacelift/crgomez-aws` and exit 0, and Spacelift starts no Proposed_Run for fork pull requests (Requirement 15 criterion 12). Only the GitHub App that owns a check run can create it, so the app ID ties the result to Spacelift. The filter uses the ID, not the slug, because an app's slug can change and its ID cannot. Commit statuses are not read: a status carries no app identity and anyone with write access can post one, and Spacelift posts check runs in this repository. A spoofed check run newer than a real Spacelift run is ignored, so the real conclusion decides; with no Spacelift check run the loop times out and the job fails.

Spacelift reports a Proposed_Run whose plan has no changes as conclusion `neutral` with title "Plan contains no changes" (check run 141642125386 on PR #17), not `success`; a plan with changes or imports concludes `success` (check run 141109190872 on PR #13, title "0 to add, 0 to change, 0 to destroy, 6 to import"). The gate passes on `success`, and on `neutral` only when the title from the same check run equals "Plan contains no changes" exactly. The title is hard-coded in the job `env:` as `SPACELIFT_NOCHANGE_TITLE` and reaches the script through `jq --arg`. Every other completed result fails and the log names the conclusion and the title, so `neutral` with any other or no title, `failure`, `cancelled`, `timed_out`, `action_required`, `skipped`, and `stale` all block the merge. The title match runs only on the check run that already passed the app filter, so a workflow cannot satisfy it by posting a neutral check under the same name. A fork pull request that touches `tf-files/` never gets a Spacelift run, so the gate times out and the pull request stays unmergeable, which is the intended outcome. A slow Proposed_Run past 42 minutes needs a manual re-run of the gate job.

The trigger includes `edited`, so a pull request whose base is changed to `master` gets a `tf-gate` run; without it, a retargeted pull request would have no `tf-gate` check and could not merge once the check is required. GitHub applies the `branches` filter to the base branch after the edit, so `branches: [master]` still matches a retarget to `master` and skips a retarget away from it. `edited` also fires on title and body edits (Greptile edits the pull request description after each review), which re-runs the gate on the same head commit; the run is idempotent and passes or waits exactly as the `synchronize` run did. The job has no `if:` to skip those edits, because a job skipped by a condition reports success, and that success would become the newest `tf-gate` check and could cover an earlier failure.

Each version was tested before merge with a stubbed `gh` against a case matrix: 12 cases for CU-G1, 16 for CU-G2 (adding a name match from another app, a spoofed success newer than a real failure, and a success commit status alone, all of which the CU-G1 gate passed), and 22 for CU-G3 (adding neutral with the no-change title, with another title, with no title, from another app, and an in-progress run that later concludes neutral). Live runs on each pull request passed for both `synchronize` and `edited` events. The required check itself trusts any GitHub Actions run named `tf-gate` (risk R-13).

Test procedure (Requirement 15 criterion 25), after both rules read back as configured:

1. Branch `bp-test-site`: change only a comment in `minimalist-sample.html`. Open the PR. Expected: `tf-gate` passes within a minute, no AWS_Stack status appears, the PR shows as mergeable.
2. Branch `bp-test-tf`: add a comment line to `tf-files/var.tf`. Open the PR. Expected: `tf-gate` stays pending while the AWS_Stack Proposed_Run plans, the PR stays unmergeable, then `tf-gate` passes after the Proposed_Run reports its zero-change plan (`neutral`, "Plan contains no changes"). Record the exact Spacelift check name and set the repository variable `SPACELIFT_AWS_CHECK_NAME` to it before this step if it was unknown; re-run the gate. The first run of this step found the `neutral` result, which the CU-G2 gate failed; CU-G3 fixed the gate and the step was repeated on the same pull request after GitHub "Update branch" (RL-BP-TEST-001, RL-BP-TEST-002).
3. Record the check-run summary text Spacelift posted (risk R-4).
4. Close both PRs without merging and delete both branches. Record all observations as Run Log RL-BP.
5. Optional, not run: open a PR from `bp-test-site` against a branch other than `master`, change its base to `master`, and record that `tf-gate` runs and passes.

### Delivery-checks workflow (Range_Drift_Workflow and Synthetic_Check)

Added by CU-A4 (Requirement 16 criterion 2). It references no action, so the commit-SHA pinning rule in Requirement 5 criterion 19 is met with nothing to pin. It has no AWS or Cloudflare credential.

`.github/workflows/delivery-checks.yml`:

```yaml
name: delivery-checks
on:
  schedule:
    - cron: "17 13 * * *"      # daily (Requirements 5.15, 10.9)
  workflow_dispatch:
permissions: {}
jobs:
  range-drift:
    runs-on: ubuntu-24.04
    timeout-minutes: 5
    concurrency:                    # serialize check-then-create so overlapping runs open no duplicate (Requirement 5.16)
      group: delivery-checks-range-drift
      cancel-in-progress: false
    permissions:
      contents: read
      issues: write
    env:
      GH_TOKEN: ${{ github.token }}
      REPO: ${{ github.repository }}
    steps:
      - name: Compare Cloudflare IPv4 list with the committed allowlist
        run: |
          set -euo pipefail
          gh api "repos/$REPO/contents/tf-files/cloudflare-ipv4.json" -H "Accept: application/vnd.github.raw" > committed.json
          curl -sS --fail --proto '=https' --max-time 20 https://www.cloudflare.com/ips-v4 -o fetched.txt
          python3 - <<'PY' > drift.md
          import hashlib, ipaddress, json, sys
          lines = [l.strip() for l in open("fetched.txt") if l.strip()]
          if not lines:
              sys.exit("fetched list is empty")                      # Requirement 5.17
          fetched = set()
          for l in lines:
              n = ipaddress.ip_network(l, strict=True)                # raises on any invalid line
              if n.version != 4:
                  sys.exit(f"not IPv4: {l}")
              fetched.add(str(n))
          committed = set(json.load(open("committed.json"))["prefixes"])
          if fetched != committed:
              digest = hashlib.sha256("\n".join(sorted(fetched)).encode()).hexdigest()[:12]
              print(digest)
              print("Added: " + ", ".join(sorted(fetched - committed)))
              print("Removed: " + ", ".join(sorted(committed - fetched)))
              print("Open a Change_Unit editing tf-files/cloudflare-ipv4.json; AWS_Stack applies it.")
          PY
          if [ -s drift.md ]; then
            title="Cloudflare IPv4 range drift $(head -n1 drift.md)"
            # Exact title match on the open issues (the search index is eventually consistent).
            open=$(gh issue list -R "$REPO" --state open --limit 500 --json title \
              | jq -r --arg t "$title" '[.[] | select(.title == $t)] | length')
            if [ "$open" = "0" ]; then gh issue create -R "$REPO" --title "$title" --body-file drift.md; fi
          fi

  synthetic:
    if: ${{ vars.SYNTHETIC_CHECK_ENABLED == 'true' }}   # Requirement 10.11
    runs-on: ubuntu-24.04
    timeout-minutes: 5
    permissions:
      contents: read
    env:
      GH_TOKEN: ${{ github.token }}
      REPO: ${{ github.repository }}
    steps:
      - name: Assert each Published_Document on Delivery_Host
        run: |
          set -euo pipefail
          gh api "repos/$REPO/contents/tf-files/published-documents.json" -H "Accept: application/vnd.github.raw" > pub.json
          python3 - <<'PY'
          import json, sys, urllib.error, urllib.request
          pub = json.load(open("pub.json")); bad = 0
          for d in pub["documents"]:
              url = f"https://{pub['delivery_host']}/{d['key']}"
              req = urllib.request.Request(url, headers={
                  "User-Agent": "crgomez-synthetic-check/1 (+https://github.com/crgomez/AmplifyAppResume)"})
              try:
                  with urllib.request.urlopen(req, timeout=15) as r:
                      status, ctype, n = r.status, r.headers.get("content-type"), len(r.read())
              except urllib.error.HTTPError as e:
                  status, ctype, n = e.code, e.headers.get("content-type"), 0
              ok = status == 200 and ctype == d["content_type"] and n == d["size_bytes"]
              print(("PASS" if ok else "FAIL"), url, status, ctype, n)
              bad += not ok
          sys.exit(1 if bad else 0)                                  # Requirement 10.10
          PY
```

The repository variable `SYNTHETIC_CHECK_ENABLED` is set to `true` only after the Requirement 5 criterion 14 purge-and-retrieve passes. Setting a repository variable is a settings change, not a file change.

The `range-drift` job's concurrency group (DV-10) serializes the read of open issues and the issue creation, so a scheduled run and a dispatched run that overlap cannot both see no open issue and open duplicates; with `cancel-in-progress: false` the second run waits and then sees the first run's issue. Observed: scheduled runs start 11 to 22 hours after their 13:17 UTC slot under GitHub load, and the Synthetic_Check passes from GitHub-hosted runners (RL-DCHK-001, RL-MONITOR-001). GitHub disables scheduled workflows in a public repository after 60 days without repository activity.

### Operator CLI sequences

Operator Records is a private directory on the Operator workstation, `~/crgomez-ops/records/`, mode `0700`, outside every repository. Baselines, version IDs, External IDs, raw test output, source addresses, and state snapshots go there. Only summaries go to the Run Log (Appendix A).

#### Operator configuration and shared library (O-13)

`~/crgomez-ops/config.env` (mode `0600`, outside every repository) holds the expected identity. It is written from live reads and then confirmed by the owner in chat before Phase 0 uses it (task 1.6). No value in it is committed.

```text
AWS_PROFILE_NAME=<profile the owner names>
AWS_REGION=us-west-2
EXPECTED_ACCOUNT_ID=<Account from a live sts get-caller-identity>
EXPECTED_CANONICAL_ID=<Owner.ID from a live get-bucket-acl on crgomez.com>
```

`~/crgomez-ops/config-write.sh <profile>` produces it and prints it for confirmation. It changes no production resource:

```bash
#!/bin/bash
set -euo pipefail
umask 077
PROFILE=${1:?usage: config-write.sh <profile>}
P=(--profile "$PROFILE" --region us-west-2)
ident=$(aws sts get-caller-identity "${P[@]}" --output json)
acct=$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["Account"])' "$ident")
arn=$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["Arn"])' "$ident")
canon=$(aws s3api get-bucket-acl --bucket crgomez.com "${P[@]}" --output json \
        | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["Owner"]["ID"])')
if ! [[ $acct =~ ^[0-9]{12}$ ]]; then echo "STOP: account is not 12 digits"; exit 1; fi
if ! [[ $canon =~ ^[0-9a-f]{64}$ ]]; then echo "STOP: canonical ID is not 64 hex characters"; exit 1; fi
cat > ~/crgomez-ops/config.env <<EOF
AWS_PROFILE_NAME=$PROFILE
AWS_REGION=us-west-2
EXPECTED_ACCOUNT_ID=$acct
EXPECTED_CANONICAL_ID=$canon
EOF
chmod 600 ~/crgomez-ops/config.env
cat ~/crgomez-ops/config.env
echo "Caller ARN: $arn"
echo "Confirm these values in chat before Phase 0 uses them."
```

After the owner confirms, the executor records the confirmation together with the file's hash:

```bash
printf '%s %s\n' "$(shasum -a 256 ~/crgomez-ops/config.env | cut -d' ' -f1)" "$(date -u +%FT%TZ)" \
  > ~/crgomez-ops/records/config-confirmed.txt
```

`~/crgomez-ops/lib.sh` is sourced by every Operator script that uses AWS credentials. It refuses to run if `config.env` changed after confirmation, builds the profile and region array, and aborts unless the live account equals `EXPECTED_ACCOUNT_ID`. Arrays keep the profile intact in both bash and zsh; scripts are still run with `bash`, never pasted into zsh, because zsh does not word-split unquoted variables.

```bash
# ~/crgomez-ops/lib.sh (bash only; sourced, not executed)
set -euo pipefail
OPS=~/crgomez-ops
CONF=$OPS/config.env
if [ ! -f "$CONF" ]; then echo "ABORT: $CONF missing (task 1.6)"; exit 1; fi
want=$(shasum -a 256 "$CONF" | cut -d' ' -f1)
got=""
if [ -f "$OPS/records/config-confirmed.txt" ]; then read -r got _ < "$OPS/records/config-confirmed.txt"; fi
if [ "$got" != "$want" ]; then echo "ABORT: config.env is not the owner-confirmed version (task 1.6)"; exit 1; fi
. "$CONF"
P=(--profile "$AWS_PROFILE_NAME" --region "$AWS_REGION")
live=$(aws sts get-caller-identity "${P[@]}" --output json \
       | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["Account"])')
if [ "$live" != "$EXPECTED_ACCOUNT_ID" ]; then
  echo "ABORT: live account $live differs from EXPECTED_ACCOUNT_ID $EXPECTED_ACCOUNT_ID"; exit 1
fi
```

Two rules apply to every Operator script:

- **Gates are capture-then-branch.** A value is captured into a variable, then tested with `if …; then …; exit 1; fi`, and every script ends with an explicit success line. A `test && { …; exit 1; }` or bare `[ … ]` as the last statement of a standalone file returns non-zero on the success path, which an executor would read as a failure and answer with a rollback.
- **Every capture that a later step reads is `--output json`.** The profile has no default output format, so text or table output would corrupt `baseline-acl.json` and the restore path. Scalar `--query` reads that are compared in place use `--output text`.

#### Phase 0: interim lockdown (Requirement 1)

The command files live in `~/crgomez-ops/phase0/`, one step per file, run as `bash ~/crgomez-ops/phase0/<file>`. Every file except `verify.sh` starts with this header:

```bash
#!/bin/bash
. ~/crgomez-ops/lib.sh
B=crgomez.com
REC=~/crgomez-ops/records/phase0      # one fixed directory for the whole phase
```

`verify.sh <step>` (Requirement 1 criterion 6) is standalone and unauthenticated. It parses each spec with `read`, which behaves the same in every shell, records a curl failure instead of aborting, and checks and logs all three objects even when one fails:

```bash
#!/bin/bash
# Usage: bash ~/crgomez-ops/phase0/verify.sh <step>. No AWS credential needed.
set -uo pipefail
step=${1:?usage: verify.sh <step>}
REC=~/crgomez-ops/records/phase0
rc=0
for spec in "crgomez-security-engineer.pdf application/pdf 482437" \
            "hero-banner.png image/png 1112252" \
            "amplify.png image/png 15651"; do
  read -r key ctype size <<< "$spec"
  got=$(curl -s -o /dev/null --max-time 10 --retry 1 \
        -w '%{http_code} %{content_type} %{size_download}' \
        "https://s3.us-west-2.amazonaws.com/crgomez.com/$key") || got="curl-error $?"
  echo "$(date -u +%FT%TZ) $step $key $got" >> "$REC/verify.log"
  if [ "$got" = "200 $ctype $size" ]; then echo "PASS $step $key"; else echo "FAIL $step $key: $got"; rc=1; fi
done
exit "$rc"
```

`10-baseline.sh` (Requirement 1 criterion 9, Requirement 2 criterion 8 input). The five filenames are fixed; `90-restore.sh` reads the same names:

```bash
aws s3api get-bucket-acl --bucket "$B" "${P[@]}" --output json > "$REC/baseline-acl.json"
aws s3api get-bucket-policy --bucket "$B" "${P[@]}" --output json \
  | /usr/bin/python3 -c 'import json,sys; sys.stdout.write(json.load(sys.stdin)["Policy"])' > "$REC/baseline-policy.json"
/usr/bin/python3 -m json.tool "$REC/baseline-policy.json" > /dev/null      # the stored document parses
if aws s3api get-public-access-block --bucket "$B" "${P[@]}" --output json > "$REC/baseline-pab.txt" 2>&1; then
  echo "STOP: a Public Access Block already exists; the recorded baseline assumed none"; exit 1
fi
if ! grep -q NoSuchPublicAccessBlockConfiguration "$REC/baseline-pab.txt"; then
  echo "STOP: unexpected get-public-access-block error"; exit 1
fi
aws s3api list-object-versions --bucket "$B" "${P[@]}" --output json > "$REC/baseline-versions.json"
for k in crgomez-security-engineer.pdf hero-banner.png amplify.png; do
  aws s3api get-object-acl --bucket "$B" --key "$k" "${P[@]}" --output json \
    | /usr/bin/python3 -c 'import json,sys; print(json.dumps({"key": sys.argv[1], "owner": json.load(sys.stdin)["Owner"]["ID"]}))' "$k"
done | /usr/bin/python3 -c 'import json,sys; print(json.dumps([json.loads(l) for l in sys.stdin], indent=2))' \
  > "$REC/baseline-owners.json"
for f in baseline-acl.json baseline-policy.json baseline-pab.txt baseline-versions.json baseline-owners.json; do
  if [ ! -s "$REC/$f" ]; then echo "STOP: $f is empty"; exit 1; fi
done
(cd "$REC" && shasum -a 256 baseline-*) > "$REC/sha256-baseline.txt"
echo "PASS: baseline captured"
```

`20-ownership.sh` (Requirement 1 criterion 5). The bucket owner and each Retained_Object owner must equal the owner-confirmed `EXPECTED_CANONICAL_ID`:

```bash
owner=$(aws s3api get-bucket-acl --bucket "$B" "${P[@]}" --query Owner.ID --output text)
if [ "$owner" != "$EXPECTED_CANONICAL_ID" ]; then echo "STOP: bucket owner differs from EXPECTED_CANONICAL_ID"; exit 1; fi
for k in crgomez-security-engineer.pdf hero-banner.png amplify.png; do
  o=$(aws s3api get-object-acl --bucket "$B" --key "$k" "${P[@]}" --query Owner.ID --output text)
  if [ "$o" != "$EXPECTED_CANONICAL_ID" ]; then echo "STOP: $k is owned by another canonical ID"; exit 1; fi
done
echo "PASS: bucket and all three Retained_Objects are owned by EXPECTED_CANONICAL_ID"
```

`30-pab.sh` (Requirement 1 criteria 2 and 8; then `verify.sh after-pab`):

```bash
aws s3api put-public-access-block --bucket "$B" "${P[@]}" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=false,RestrictPublicBuckets=false
echo "PASS: interim Public Access Block applied; next: bash ~/crgomez-ops/phase0/verify.sh after-pab"
```

`40-policy.sh` (Requirement 1 criterion 3; then `verify.sh after-policy`). The verbatim policy stays at `$REC/interim-policy.json` for Requirement 8 criterion 1:

```bash
ipa=$(aws s3api get-public-access-block --bucket "$B" "${P[@]}" \
      --query PublicAccessBlockConfiguration.IgnorePublicAcls --output text)
if [ "$ipa" != "True" ]; then echo "STOP: IgnorePublicAcls reads $ipa"; exit 1; fi
cat > "$REC/interim-policy.json" <<'EOF'
{"Version":"2012-10-17","Statement":[{"Sid":"InterimRetainedObjectsRead","Effect":"Allow","Action":"s3:GetObject","Resource":["arn:aws:s3:::crgomez.com/hero-banner.png","arn:aws:s3:::crgomez.com/crgomez-security-engineer.pdf","arn:aws:s3:::crgomez.com/amplify.png"],"Principal":"*"}]}
EOF
aws s3api put-bucket-policy --bucket "$B" "${P[@]}" --policy "file://$REC/interim-policy.json"
echo "PASS: interim policy applied; next: bash ~/crgomez-ops/phase0/verify.sh after-policy"
```

`50-acl.sh` (Requirement 1 criterion 1; then `verify.sh after-acl`):

```bash
aws s3api put-bucket-acl --bucket "$B" "${P[@]}" --acl private
uris=$(aws s3api get-bucket-acl --bucket "$B" "${P[@]}" --query 'Grants[].Grantee.URI' --output text)
if printf '%s\n' "$uris" | grep -qE 'AllUsers|AuthenticatedUsers'; then
  echo "ROLLBACK: group grant remains"; exit 1
fi
echo "PASS: no AllUsers or AuthenticatedUsers grant; next: bash ~/crgomez-ops/phase0/verify.sh after-acl"
```

`90-restore.sh`, the rollback for Requirement 1 criterion 7. The PAB must be deleted first, because `BlockPublicAcls=true` rejects re-applying the baseline AllUsers grant (open item A-13). PAB deletion is eventually consistent, so the script polls until S3 reports no configuration before it restores the policy and ACL:

```bash
aws s3api delete-public-access-block --bucket "$B" "${P[@]}"
gone=no
for i in $(seq 1 10); do
  if out=$(aws s3api get-public-access-block --bucket "$B" "${P[@]}" --output json 2>&1); then
    sleep 2                                                 # still present
  elif grep -q NoSuchPublicAccessBlockConfiguration <<< "$out"; then
    gone=yes; break
  else
    echo "STOP: get-public-access-block failed: $out"; exit 1
  fi
done
if [ "$gone" != yes ]; then echo "STOP: Public Access Block still present after 10 attempts"; exit 1; fi
aws s3api put-bucket-policy --bucket "$B" "${P[@]}" --policy "file://$REC/baseline-policy.json"
aws s3api put-bucket-acl --bucket "$B" "${P[@]}" --access-control-policy "file://$REC/baseline-acl.json"
echo "PASS: baseline restored; next: bash ~/crgomez-ops/phase0/verify.sh after-restore, then RL-RESTORE"
```

#### Phase 0: deletions (Requirement 2)

`60-dispositions.sh` (Requirement 2 criteria 5 and 8, before any delete):

```bash
printf '%s\n' "crgomez-seceng-ir.pdf retain" "unpublished-variant-a.pdf delete" \
  "IMG.png delete" "city.png delete" "patern.png delete" "snapseed.png delete" > "$REC/dispositions.txt"
aws s3api list-object-versions --bucket "$B" "${P[@]}" --output json \
  --query 'Versions[?IsLatest==`false`].{key:Key,version_id:VersionId}' > "$REC/preexisting-noncurrent.json"
n=$(/usr/bin/python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])) or []))' "$REC/preexisting-noncurrent.json")
if [ "$n" -lt 1 ]; then echo "STOP: expected at least one pre-existing noncurrent version (R2.8)"; exit 1; fi
echo "PASS: dispositions recorded; $n pre-existing noncurrent versions recorded"
```

`70-precondition.sh` (Requirement 2 criterion 2):

```bash
ver=$(aws s3api get-bucket-versioning --bucket "$B" "${P[@]}" --query Status --output text)
ipa=$(aws s3api get-public-access-block --bucket "$B" "${P[@]}" \
      --query PublicAccessBlockConfiguration.IgnorePublicAcls --output text)
if [ "$ver" != "Enabled" ] || [ "$ipa" != "True" ]; then
  echo "STOP: versioning=$ver IgnorePublicAcls=$ipa"; exit 1
fi
date -u +%FT%TZ > "$REC/safety-read-at.txt"
date -u +%s > "$REC/safety-read-epoch.txt"
echo "PASS: preconditions hold; the first delete must start within 60 minutes"
```

`80-delete.sh` (Requirement 2 criteria 1 and 7). The version ID is guarded and URL-encoded by curl, because S3 version IDs can contain `+`, `/`, and `=`, and an empty or `None` ID would still draw a 403 without probing any real version:

```bash
read -r t0 < "$REC/safety-read-epoch.txt"
if [ $(( $(date -u +%s) - t0 )) -gt 3600 ]; then echo "STOP: safety read is older than 60 minutes; re-run 70"; exit 1; fi

# First delete alone, then prove its prior version is refused anonymously (R2.7)
aws s3api delete-object --bucket "$B" "${P[@]}" --key "patern.png" --output json > "$REC/delete-patern.json"
V=$(aws s3api list-object-versions --bucket "$B" "${P[@]}" --prefix "patern.png" \
     --query 'Versions[?Key==`patern.png`]|[0].VersionId' --output text)
if ! { [ -n "$V" ] && [ "$V" != "None" ]; }; then echo "STOP: no prior version ID found for patern.png"; exit 1; fi
s=$(curl -s -o /dev/null --max-time 10 -w '%{http_code}' --get --data-urlencode "versionId=$V" \
     "https://s3.us-west-2.amazonaws.com/crgomez.com/patern.png") || s="curl-error $?"
if [ "$s" != "403" ]; then echo "STOP: version read returned $s (R2.7); issue no further deletes"; exit 1; fi

# Remaining four, one key-only request each; the spaced key is one literal argument (R2.1)
for k in "unpublished-variant-a.pdf" "IMG.png" "city.png" "snapseed.png"; do
  aws s3api delete-object --bucket "$B" "${P[@]}" --key "$k" --output json >> "$REC/delete-others.json"
done
echo "PASS: five key-only deletes issued"
```

`85-record.sh` (Requirement 2 criterion 3) checks the markers and writes the Negative_Access_Test inputs:

```bash
aws s3api list-object-versions --bucket "$B" "${P[@]}" --output json > "$REC/post-delete-versions.json"
/usr/bin/python3 - "$REC" <<'PY'
import json, os, sys
rec = sys.argv[1]
d = json.load(open(os.path.join(rec, "post-delete-versions.json")))
deleted = ["unpublished-variant-a.pdf", "IMG.png", "city.png", "patern.png", "snapseed.png"]
markers = {m["Key"] for m in d.get("DeleteMarkers", []) if m["IsLatest"]}
missing = [k for k in deleted if k not in markers]
if missing:
    sys.exit(f"STOP: no current delete marker for {missing}")
noncurrent = []
for k in deleted:                                   # exact key match: the spaced key is one key
    vs = sorted((v for v in d.get("Versions", []) if v["Key"] == k and not v["IsLatest"]),
                key=lambda v: v["LastModified"], reverse=True)
    if not vs or not vs[0]["VersionId"]:
        sys.exit(f"STOP: no noncurrent version for {k}")
    noncurrent.append({"key": k, "version_id": vs[0]["VersionId"]})
pre = json.load(open(os.path.join(rec, "preexisting-noncurrent.json"))) or []
out = os.path.expanduser("~/crgomez-ops/records/nat-inputs.json")
with open(out, "w") as f:
    json.dump({"legacy_deleted_noncurrent": noncurrent, "legacy_preexisting_noncurrent": pre,
               "content_current_versions": {}}, f, indent=2)
print(f"PASS: recorded {len(noncurrent)} deleted-object versions and {len(pre)} pre-existing versions")
PY
```

No lifecycle rule and no version-specific delete touches Legacy_Bucket for at least 90 days (R2.6). Recovery of a deleted object is `aws s3api copy-object --bucket crgomez.com "${P[@]}" --key "<key>" --copy-source "crgomez.com/<url-encoded key>?versionId=<url-encoded id>"`.

#### Phase 1 step 1: bootstrap (Requirement 15 criteria 10, 18, 27)

1. Verify each Requirement 15 criterion 27 capability in the Spacelift UI and record Run Log RL-FREE. The documentation verdicts are in [Spacelift Free-plan verdicts](#spacelift-free-plan-verdicts).
2. Harden Legacy_State_Bucket (R15.18): record `get-public-access-block` and `get-bucket-encryption` for `crgomez.com-state`; set all four PAB flags `true` and default `AES256` where missing.
3. Snapshot the state: `aws s3 cp s3://crgomez.com-state/crgomez/terraform.tfstate "$REC/aws.tfstate" "${P[@]}"`. Record `serial`, `lineage`, `terraform_version`. Nobody runs `terraform` against the S3 backend from this point.
4. Create AWS_Stack with the settings table above, choosing Spacelift-managed state and uploading `aws.tfstate`. Set the non-secret stack variable `TF_VAR_aws_account_id` to `EXPECTED_ACCOUNT_ID` from `config.env`, so the CU-A1 Proposed_Run can satisfy `allowed_account_ids`. Confirm that the GitHub integration's VCS check options "Create check on failures only" and "Skip unchanged stacks" are both off. The stack has deletion protection on, so its rollback turns protection off before deleting the stack.
5. Create the two AWS integrations in Spacelift naming the role ARNs. Read each External ID from the attach dialog into `records/spacelift-external-ids.txt` (`plan=<id>`, `apply=<id>`). Read the Spacelift AWS principal account shown on the integration screen into `records/spacelift-principal.txt`, and set it as the non-secret stack variable `TF_VAR_spacelift_aws_account_id`. The value depends on whether the tenant is hosted at `spacelift.io` or `us.spacelift.io` (research finding 6), so it is never assumed.
6. Render the four documents mechanically with `render-iam.py` from `tf-files/spacelift-iam.json` in the `cu-a2-imports` worktree (see CU-A2), then create the roles with owner credentials (same names `terraform-aws-plan` and `terraform-aws-apply`):

```bash
. ~/crgomez-ops/lib.sh
REC=~/crgomez-ops/records
/usr/bin/python3 ~/crgomez-ops/iam/render-iam.py --repo ~/crgomez-ops/worktrees/cu-a2-imports \
  --account-id "$EXPECTED_ACCOUNT_ID" --spacelift-principal-file "$REC/spacelift-principal.txt" \
  --external-ids-file "$REC/spacelift-external-ids.txt" --out "$REC"
aws iam create-role "${P[@]}" --role-name spacelift-crgomez-plan --max-session-duration 3600 \
  --assume-role-policy-document "file://$REC/plan-trust.json" --output json > /dev/null
aws iam put-role-policy "${P[@]}" --role-name spacelift-crgomez-plan --policy-name terraform-aws-plan \
  --policy-document "file://$REC/plan-policy.json"
aws iam create-role "${P[@]}" --role-name spacelift-crgomez-apply --max-session-duration 3600 \
  --assume-role-policy-document "file://$REC/apply-trust.json" --output json > /dev/null
aws iam put-role-policy "${P[@]}" --role-name spacelift-crgomez-apply --policy-name terraform-aws-apply \
  --policy-document "file://$REC/apply-policy.json"
echo "PASS: integration roles created"
```

7. Attach the plan integration as read only and the apply integration as write only. Spacelift tests the assume-role at attach time.
8. Set the two `TF_VAR_spacelift_*_external_id` stack variables as secrets. AWS_Stack now carries four `TF_VAR_` variables and no static AWS key.

Any later change to the roles follows Requirement 15 criterion 11: discard the tracked run, apply with owner credentials, confirm the next plan shows zero changes for those resources.

#### Phase 1 step 4: Cloudflare state migration (Requirement 15 criteria 16, 21, 22)

As designed:

1. Lock Terraform Cloud workspace `terraform-cf-waf` (risk R-12).
2. In a local clone still carrying the `cloud` block: `terraform login`, `terraform init`, `terraform state pull > "$REC/cf.tfstate"`.
3. Create the Cloudflare API token (table above); create context `cloudflare-zone-token`; create Cloudflare_Stack with Spacelift-managed state and the uploaded `cf.tfstate`; attach the context; add the dependency on AWS_Stack.
4. Open CU-C1. Gate: the Proposed_Run and then the tracked run plan zero changes.
5. After the zero-change verification: keep the workspace locked, revoke the old Cloudflare token used by the workspace, delete the `TF_API_TOKEN` secret. Delete the local `cf.tfstate` copy from the clone directory; the Operator Records copy is kept as the rollback snapshot.

As run, because the Terraform Cloud UI was unavailable (DV-1, Requirement 15 criterion 30):

1. Confirm that the `Terraform` workflow in `crgomez/Terraform-CF-WAF` is the only workflow and has no queued or in-progress run, then disable it (`gh workflow disable`) in place of the workspace lock. No Terraform Cloud call is made beyond an unauthenticated API ping, and no Terraform Cloud token is created.
2. Create the Cloudflare API token (table above) and context `cloudflare-zone-token`.
3. Create Cloudflare_Stack with empty Spacelift-managed state (no `cf.tfstate`), deletion protection on, and the VCS check options off; attach the context; add the dependency on AWS_Stack. The private repository must be in the Spacelift GitHub App installation first, or stack creation fails to resolve it.
4. Add the `import` block to CU-C1 (task 7.29) and open CU-C1. Gate: the Proposed_Run and then the tracked run plan 1 to import, 0 to add, 0 to change, 0 to destroy; a fresh tracked run afterwards reports no changes.
5. After the verification: delete the `TF_API_TOKEN` secret and revoke the old Cloudflare token at Cloudflare. CU-C1 has already deleted the workflow file. The Terraform Cloud token in the deleted secret cannot be revoked without Terraform Cloud; nothing uses it any more. A pre-feature branch that still carried the workflow file was deleted with owner approval. There is no `cf.tfstate` copy to delete. Rollback for the stack is: turn deletion protection off, delete the stack; the context and token are unaffected.

The AWS-side equivalents after CU-A1 passes: retain Legacy_State_Bucket for 30 days, then delete `crgomez/terraform.tfstate` and all its noncurrent versions (R15.19). The CU-A1 gate was verified on 2026-11-28T19:45Z, so the retention ends on 2026-12-28T19:45Z. The deletion is implemented by the S3 Lifecycle configuration in [CU-A6](#cu-a6-legacy_state_bucket-retention-by-s3-lifecycle-requirement-15-criterion-19), not by a manual delete.

#### Phase 2 step 2: content migration (Requirement 4)

The migration uses the same upload helper as Publish_Workflow (Requirement 16 criterion 10). Downloading from Legacy_Bucket is a separate step, so `put.sh` takes a local file and serves later publishes unchanged. S3 verifies the SHA-256 on upload. The helpers live in `~/crgomez-ops/publish/` and start with `. ~/crgomez-ops/lib.sh`.

`fetch-legacy.sh <src_key> <local_file> <expected_size>` (Requirement 4 criterion 2, the source record):

```bash
#!/bin/bash
. ~/crgomez-ops/lib.sh
src=$1 dst=$2 want=$3
aws s3api get-object --bucket crgomez.com --key "$src" "${P[@]}" --output json "$dst" > /dev/null
size=$(wc -c < "$dst" | tr -d ' ')
if [ "$size" != "$want" ]; then echo "STOP: source size mismatch $src: $size != $want"; exit 1; fi
hex=$(shasum -a 256 "$dst" | cut -d' ' -f1)
b64=$(printf '%s' "$hex" | xxd -r -p | base64)
echo "$(date -u +%FT%TZ) source $src size=$size sha256_hex=$hex sha256_b64=$b64" >> ~/crgomez-ops/records/migration.log
echo "PASS: fetched $src"
```

`put.sh <local_file> <dst_key> <content_type> <cache_control> <expected_size> [content_disposition]` (Requirement 4 criteria 3 to 7, Requirement 9 criterion 1). It logs the SHA-256 in hex and in base64, so the log compares directly with the `ChecksumSHA256` value that `head-object` returns:

```bash
#!/bin/bash
. ~/crgomez-ops/lib.sh
f=$1 key=$2 ctype=$3 cc=$4 want=$5 disp=${6:-}
D=crgomez-content
size=$(wc -c < "$f" | tr -d ' ')
if [ "$size" != "$want" ]; then echo "STOP: size mismatch $f: $size != $want"; exit 1; fi
hex=$(shasum -a 256 "$f" | cut -d' ' -f1)
b64=$(printf '%s' "$hex" | xxd -r -p | base64)
echo "$(date -u +%FT%TZ) upload $f -> $key size=$size sha256_hex=$hex sha256_b64=$b64" >> ~/crgomez-ops/records/migration.log
args=(--bucket "$D" --key "$key" --body "$f" --content-type "$ctype" --cache-control "$cc" --checksum-sha256 "$b64")
if [ -n "$disp" ]; then args+=(--content-disposition "$disp"); fi
aws s3api put-object "${args[@]}" "${P[@]}" --output json > /dev/null
echo "$(date -u +%FT%TZ) readback $key" >> ~/crgomez-ops/records/migration.log
aws s3api head-object --bucket "$D" --key "$key" "${P[@]}" --checksum-mode ENABLED --output json \
  --query '{size:ContentLength,sha256_b64:ChecksumSHA256,content_type:ContentType,cache_control:CacheControl,content_disposition:ContentDisposition,version_id:VersionId}' \
  | tee -a ~/crgomez-ops/records/migration.log
echo "PASS: uploaded $key"
```

`migrate.sh` (Phase 2 step 2) runs the download step, then the uploads:

```bash
#!/bin/bash
. ~/crgomez-ops/lib.sh
S=~/crgomez-ops/records/migration; mkdir -p "$S"; chmod 700 "$S"
H=~/crgomez-ops/publish
pab=$(aws s3api get-public-access-block --bucket crgomez-content "${P[@]}" --output text \
      --query 'PublicAccessBlockConfiguration.[BlockPublicAcls,IgnorePublicAcls,BlockPublicPolicy,RestrictPublicBuckets]')
if [ "$(echo $pab)" != "True True True True" ]; then echo "STOP: Content_Bucket PAB reads $pab (R3.3)"; exit 1; fi
bash "$H/fetch-legacy.sh" crgomez-seceng-ir.pdf "$S/resume.pdf" 221604
bash "$H/fetch-legacy.sh" hero-banner.png "$S/hero-banner.png" 1112252
bash "$H/fetch-legacy.sh" amplify.png "$S/favicon.png" 15651
bash "$H/put.sh" "$S/resume.pdf" docs/resume.pdf application/pdf "max-age=3600" 221604 'inline; filename="carlos-gomez-resume.pdf"'
bash "$H/put.sh" "$S/hero-banner.png" img/hero-banner.png image/png "max-age=604800" 1112252
bash "$H/put.sh" "$S/favicon.png" img/favicon.png image/png "max-age=604800" 15651
printf 'Access canary for crgomez-content. Intentionally unpublished.\n' > "$S/access-canary.txt"
aws s3api put-object --bucket crgomez-content --key docs/access-canary.txt --body "$S/access-canary.txt" \
  --content-type text/plain "${P[@]}" --output json > /dev/null                 # R4.11
ct=$(aws s3api head-object --bucket crgomez-content --key docs/access-canary.txt "${P[@]}" --query ContentType --output text)
if [ "$ct" != "text/plain" ]; then echo "STOP: canary Content-Type reads $ct"; exit 1; fi
echo "PASS: three objects and the Canary_Object uploaded"
```

The Operator compares each `source` line's `sha256_b64` with the matching upload's `sha256_b64` and the `head-object` `sha256_b64`, and checks size and metadata; any mismatch triggers a re-upload under Requirement 4 criterion 8. Version history stays in Legacy_Bucket only (R4.9).

#### Publish_Workflow (Requirement 9)

| Step | Action | Requirement |
| --- | --- | --- |
| 1 | New key only: Change_Unit adding the document to `published-documents.json`; confirm the applied policy lists it in both statements before citing the URL | 9.6, 14.3 |
| 2 | Replacement only: record the current version ID: `aws s3api head-object --bucket crgomez-content --key <key> "${P[@]}" --query VersionId --output text` (`record-version.sh`). A new key has no current version, so `head-object` fails; `record-version.sh` stops with a message saying the step applies only to a replacement | 9.9 |
| 3 | Upload the new local file with `put.sh <file> <key> …`: explicit `Content-Type`, `Cache-Control` (`max-age=3600` resume, `max-age=604800` images), and for the resume `Content-Disposition: inline; filename="carlos-gomez-resume.pdf"` | 9.1 |
| 4 | Read back metadata; for `docs/resume.pdf` confirm `Content-Disposition` equals the value above. A missing value means re-upload and repeat step 5 | 9.8, 9.10 |
| 5 | After the upload completes, purge by URL: dashboard Caching → Configuration → Custom Purge, or `POST /zones/{zone}/purge_cache` `{"files":["https://field.crgomez.com/<key>"]}` with the local purge token (O-12) | 9.2, 9.7 |
| 6 | Verify through Delivery_Host: 200, `Content-Type` as uploaded, body length equal to the new size; up to 3 attempts across at least 5 minutes | 9.5 |
| 7 | If the size changed, Change_Unit updating `size_bytes` in `published-documents.json` in the same publish, so the Synthetic_Check expects the new size | 9.11 |
| Rollback | Replacement: `rollback.sh`: `aws s3api copy-object --bucket crgomez-content "${P[@]}" --key <key> --copy-source "crgomez-content/<key>?versionId=<url-encoded recorded id>"`, then purge by URL | 9.9 |
| Rollback, first upload of a new key | Soft-delete the new object with a key-only `aws s3api delete-object --bucket crgomez-content --key <key> "${P[@]}"`, which adds a delete marker and leaves the uploaded content recoverable as a noncurrent version; then a Change_Unit removing the key from `published-documents.json`, and purge by URL | 9.6, 14.3 |

Staleness when a purge is skipped (Requirement 9 criteria 3 and 4):

| Object | `max-age` | Edge copy stale for at most | Client copy stale for at most |
| --- | --- | --- | --- |
| `docs/resume.pdf` | 3600 s | 1 hour after the Edge's last origin fetch | 1 hour after that client's fetch, so up to about 2 hours after the upload in the worst case |
| `img/hero-banner.png`, `img/favicon.png` | 604800 s | 7 days after the Edge's last origin fetch | 7 days after that client's fetch, so up to about 14 days after the upload |

A purge resets only the Edge copy; client copies follow their own `max-age` (Requirement 9 criterion 7).

#### Delivery verification (Requirement 5 criterion 14, Requirement 6 criterion 6)

```sh
U=https://field.crgomez.com/docs/resume.pdf
# purge U (dashboard or purge token), then:
curl -s -D - -o /tmp/resume.pdf --max-time 10 "$U" | grep -i -E '^(HTTP|content-type|cache-control|cf-ray|cf-cache-status|x-amz-)'
wc -c < /tmp/resume.pdf          # must equal 221604
curl -s -H "Authorization: Bearer $CF_READ_TOKEN" \
  https://api.cloudflare.com/client/v4/zones/<ZONE_ID>/settings/ssl | python3 -c 'import json,sys;print(json.load(sys.stdin)["result"]["value"])'   # strict
```

Pass: HTTP 200, `cf-ray` present, no `x-amz-request-id` or `x-amz-id-2`, length equals the stored size, mode `strict`. A missing `cf-ray` is a failure meaning the request reached S3 directly. Values go to Run Log RL-DELIVERY.

The same purged request serves the logging check in Requirement 10 criterion 4: no earlier than 24 hours later, the Operator syncs the log prefix as in the log review helper ([Error Handling](#error-handling)) and searches for `docs/resume.pdf` in records timestamped after the purge. No record after 24 hours is a logging configuration failure.

#### SSL pre-checks and 526 rollback (Requirement 6 criteria 14-16)

```sh
# Origin hostname that the www and apex records point at (Amplify's CloudFront distribution),
# read from the Cloudflare DNS records page.
ORIGIN=<xxxx>.cloudfront.net
for name in www.crgomez.com crgomez.com; do
  echo | openssl s_client -connect "$ORIGIN:443" -servername "$name" \
    -verify_hostname "$name" -verify_return_error 2>/dev/null \
    | grep -E 'Verify return code|subject=|issuer='
  echo | openssl s_client -connect "$ORIGIN:443" -servername "$name" 2>/dev/null \
    | openssl x509 -noout -enddate -ext subjectAltName
done
```

Pass: `Verify return code: 0 (ok)` for both names, `notAfter` in the future, SAN covering each name. The apex check applies because the apex is proxied to CloudFront. After CU-C2 applies, `curl -sI https://www.crgomez.com/` and `curl -sI https://crgomez.com/` must not return 526, and `www` must return 200. On 526: revert CU-C2, set the recorded mode in the dashboard at once, confirm `www` returns 200 before any later Change_Unit merges, and fill in Run Log RL-HALT.

Observed at the first run (task 12.3, 2026-12-06): the origin served the Amplify-managed certificate `CN=*.crgomez.com` (SAN `*.crgomez.com`, `crgomez.com`), which expired on 2021-12-15, so Full (strict) would have returned 526 for `www` and the apex. The zone was on Full, which does not validate the origin certificate. Cause: Amplify renews its managed certificate only while the validation CNAME it lists is in DNS, and that record was absent from the Cloudflare-managed zone (NXDOMAIN on public resolvers) ([Amplify certificates](https://docs.aws.amazon.com/amplify/hosting/userguide/using-certificates.html), [custom domain managed by Cloudflare](https://docs.aws.amazon.com/amplify/hosting/userguide/to-add-a-custom-domain-managed-by-cloudflare.html)). The sequence halted before the CU-C2 merge (DV-11).

Fix (tasks 12.6 to 12.8):

1. Request a customer ACM certificate in `us-east-1` for `crgomez.com` and `*.crgomez.com`, RSA 2048, DNS validation. Amplify accepts ACM certificates from `us-east-1` only ([Amplify certificates](https://docs.aws.amazon.com/amplify/hosting/userguide/using-certificates.html)). An unvalidated request times out after 72 hours.
2. Add its validation CNAME as DNS only through CU-C2a; ACM reports the certificate ISSUED once the record resolves.
3. Switch the Amplify domain to it: `aws amplify update-domain-association --certificate-settings type=CUSTOM,customCertificateArn=<ARN>`, keeping the existing sub-domain settings. The switch causes no downtime for the active domain ([update a certificate](https://docs.aws.amazon.com/amplify/hosting/userguide/to-update-certificate.html)). The API omits `prefix` for the apex sub-domain, so a script must read it with a default of `""`.
4. Re-run the pre-check above. Result on 2026-12-07: verify return code 0 for both names, `notAfter` 2027-06-23, SAN covering both names, chain to Amazon Root CA 1.

ACM renews the certificate only while it is in use by the Amplify domain and the CU-C2a record stays in public DNS as DNS only ([DNS renewal](https://docs.aws.amazon.com/acm/latest/userguide/dns-renewal-validation.html)); managed renewal starts about 45 days before expiry. The old Amplify-managed validation record is not in the zone and is not added back. The certificate ARN and the validation record values stay in Operator Records.

#### Site repoint (Requirement 7)

```sh
test "$(grep -o 'https://s3.us-west-2.amazonaws.com/crgomez.com/' index.html | wc -l | tr -d ' ')" = 7
python3 - <<'PY'
p = "index.html"; s = open(p).read()
m = {"https://s3.us-west-2.amazonaws.com/crgomez.com/hero-banner.png?v=2": "https://field.crgomez.com/img/hero-banner.png",
     "https://s3.us-west-2.amazonaws.com/crgomez.com/amplify.png": "https://field.crgomez.com/img/favicon.png",
     "https://s3.us-west-2.amazonaws.com/crgomez.com/crgomez-security-engineer.pdf": "https://field.crgomez.com/docs/resume.pdf"}
for old, new in m.items():
    s = s.replace(old, new)
assert "s3.us-west-2.amazonaws.com" not in s and s.count("https://field.crgomez.com/") == 7
open(p, "w").write(s)
PY
grep -rn 's3.us-west-2.amazonaws.com' index.html minimalist-sample.html css js && exit 1 || true   # R7.8
```

Only URL values change; `rel=icon`, `target="_blank"`, and every other attribute stay as they are, and no `download` attribute is added. After Amplify reports a successful deploy:

```sh
for u in https://field.crgomez.com/img/hero-banner.png https://field.crgomez.com/img/favicon.png \
         https://field.crgomez.com/docs/resume.pdf; do
  curl -s -o /dev/null -D /tmp/h --max-time 10 -w '%{http_code} %{content_type} %{size_download}\n' "$u"
  grep -qi '^cf-ray:' /tmp/h || echo "FAIL no cf-ray $u"
done                                                            # R7.5; retry up to 3 times, 60 s apart
curl -s https://www.crgomez.com/ | grep -o 'https://field.crgomez.com/' | wc -l   # 7 (R7.7)
curl -s https://www.crgomez.com/ | grep -c 's3.us-west-2.amazonaws.com'           # 0 (R7.7)
```

The seven references map to three distinct URLs; each URL is checked once per attempt, which covers all seven references. A 200 with `text/html` or without `cf-ray` is a failure (R7.6). The HTML served at `www` differs from the Amplify default domain only by one inline script that Cloudflare injects before `</body>`, which carries no URL that the counts look for. Then re-scrape `https://crgomez.com/` in LinkedIn Post Inspector and the Facebook Sharing Debugger (R7.9). Without a Facebook account, the Facebook step is the crawler-UA substitute (DV-13):

```sh
UA='facebookexternalhit/1.1 (+http://www.facebook.com/externalhit_uatext.php)'
curl -sL -A "$UA" --max-time 10 https://crgomez.com/ | grep -o '<meta property="og:image[^>]*>'
curl -s -o /dev/null -A "$UA" --max-time 10 -w '%{http_code} %{content_type} %{size_download}\n' \
  https://field.crgomez.com/img/hero-banner.png                 # 200 image/png 1112252
```

The substitute shows what Facebook's crawler receives; it does not refresh Facebook's cached preview.

#### Final lockdown checks (Requirement 8)

During the 72-hour to 14-day window, repeat the social re-scrape and confirm each returned preview image URL is on Delivery_Host with HTTP 200 (R8.2); the Facebook step uses the crawler-UA substitute above when the owner has no Facebook account. LinkedIn Post Inspector shows its own CDN copy of the image, not the origin URL, so the origin is checked with the `LinkedInBot/1.0` user agent. After CU-A5 applies:

```bash
#!/bin/bash
. ~/crgomez-ops/lib.sh
if out=$(aws s3api get-bucket-policy --bucket crgomez.com "${P[@]}" --output json 2>&1); then
  echo "FAIL: a Legacy_Bucket policy still exists"; exit 1
fi
if ! grep -q NoSuchBucketPolicy <<< "$out"; then echo "FAIL: unexpected error: $out"; exit 1; fi
pab=$(aws s3api get-public-access-block --bucket crgomez.com "${P[@]}" --output text \
  --query 'PublicAccessBlockConfiguration.[BlockPublicAcls,IgnorePublicAcls,BlockPublicPolicy,RestrictPublicBuckets]')
if [ "$(echo $pab)" != "True True True True" ]; then echo "FAIL: PAB reads $pab"; exit 1; fi
echo "PASS: no Legacy_Bucket policy; all four PAB flags true"
```

Then run the Negative_Access_Test with `--phase post-lockdown` (R8.4, R11.9).

#### CloudTrail evidence (Requirement 15 criterion 29)

The assume-role session name, and so the CloudTrail username, is `<run-id>@<stack>@<account-name>` (observed in RL-CLOUDTRAIL-001 to RL-CLOUDTRAIL-003), not the bare run ID that the DOC-1 text assumed ([AWS integration](https://docs.spacelift.io/integrations/cloud-providers/aws)). A lookup by the bare run ID returns no events. S3 bucket-configuration calls are recorded in `us-west-2`; IAM is a global service whose events are recorded in `us-east-1`, so the IAM reads of a plan appear only in a `us-east-1` lookup.

```bash
#!/bin/bash
. ~/crgomez-ops/lib.sh      # sets P (profile and region) and runs the live account guard
aws cloudtrail lookup-events "${P[@]}" \
  --lookup-attributes AttributeKey=Username,AttributeValue=<run-id>@<stack>@<account-name> \
  --start-time <apply-start> --end-time <apply-end> \
  --query 'Events[].{name:EventName,time:EventTime,arn:CloudTrailEvent}' --output json \
  | python3 -c 'import json,sys; [print(e["name"], e["time"], json.loads(e["arn"])["userIdentity"]["arn"]) for e in json.load(sys.stdin)]'
aws cloudtrail lookup-events "${P[@]}" \
  --lookup-attributes AttributeKey=Username,AttributeValue=<ADMIN_IAM_USER> \
  --start-time <apply-start> --end-time <apply-end> --query 'Events[?starts_with(EventName, `Put`) || starts_with(EventName, `Delete`) || starts_with(EventName, `Create`)].EventName'
```

Pass: every S3 bucket-configuration write in the window shows `assumed-role/spacelift-crgomez-apply/<run-id>@<stack>@<account-name>`, and the second query returns no S3 bucket-configuration write, in `us-west-2` or `us-east-1`. The window is the apply phase plus five minutes on each side. A write that S3 rejects with `OperationAborted` (a conflicting concurrent operation on the same bucket) is retried by the provider and counts with the retry. The Operator avoids owner-credential bucket writes during that window. Output is saved to Operator Records within 90 days; Run Log RL-CLOUDTRAIL holds the summary. When a Change_Unit needs an out-of-band role change under Requirement 15 criterion 11 (CU-A6, D-4), the owner's `iam:PutRolePolicy` calls fall before the window and are recorded separately in the same capture, so they do not count against the pass condition.

### Negative_Access_Test and Owner_Access_Check

#### Structure

| Part | Design |
| --- | --- |
| Location | Operator workstation, `~/crgomez-ops/nat/nat.py` (O-3). Source below; its SHA-256 is recorded in each Run Log RL-NAT entry |
| Runtime | Python 3.9 or later, standard library only (O-4) |
| Isolation (R11.1) | Run as `env -i HOME="$(mktemp -d)" PATH=/usr/bin:/bin python3 nat.py …`. The script refuses to start if any `AWS_*`, `CLOUDFLARE_*`, or `CF_API*` variable is set or `~/.aws/credentials` or `~/.aws/config` exists under `HOME`. Environment proxies are ignored. It runs on the Operator workstation, which has no instance or container role |
| Request rules | Unsigned GET, 10-second timeout, at most 2 retries and only on transport failure, no redirect following |
| Inputs | `--repo` (local clone, for `published-documents.json` and `cloudflare-ipv4.json`) and `--inputs` (private JSON with version IDs, schema in [Data Models](#data-models)). Input shape is itself asserted: exactly 5 deleted-object versions, at least 1 pre-existing version, a version ID for every published key, and no empty key or version ID. A short or empty list fails the run instead of passing with nothing checked |
| Archive integrity | Moved to the Owner_Access_Check. Without list permission S3 answers a version-specific GET for a nonexistent version with 403, not 404, so an anonymous test cannot tell a purged version from a refused one (open item A-14) |
| Output | Private JSON report at `--out` (contains the source address); one summary line plus the scope statement on stdout; exit status non-zero on any failed assertion |
| Cache defeat (R11.12) | One random nonce per execution appended as `nat=<nonce>` to every Delivery_Host URL; every Delivery_Host response must not carry `cf-cache-status: HIT` |

#### Assertion matrix by run

| Assertion | Requirement | `post-phase0` | `post-repoint` | `post-lockdown` |
| --- | --- | --- | --- | --- |
| Legacy `ListBucket` exactly 403 | 11.2 | ✓ | ✓ | ✓ |
| Legacy `ListBucketVersions` exactly 403 | 11.3 | ✓ | ✓ | ✓ |
| Six Unreferenced_Object keys exactly 403; 404 fails | 11.4 | ✓ | ✓ | ✓ |
| Input counts: exactly 5 deleted-object versions, at least 1 pre-existing version, no empty version ID | 11.5, 11.13 | ✓ | ✓ | ✓ |
| Recorded deleted-object noncurrent versions exactly 403; 200 is an authorization failure | 11.5 | ✓ | ✓ | ✓ |
| Pre-existing noncurrent versions, same rule | 11.13 | ✓ | ✓ | ✓ |
| Archive integrity: every recorded version exists (authenticated `head-object --version-id`, Owner_Access_Check `archive`) | 11.5, 11.13 (A-14) | ✓ | ✓ | ✓ |
| Retained_Objects 200 with recorded type and size (interim state) | 1.6 | ✓ | ✓ | |
| Retained_Objects 403 | 8.4, 11.9 | | | ✓ |
| Content `ListBucket` 403, no listing body | 11.6 | | ✓ | ✓ |
| Content `ListBucketVersions` 403, no listing body | 11.14 | | ✓ | ✓ |
| Source address outside the allowlist | 11.7 | | ✓ | ✓ |
| Direct published-key GET 403 | 11.7 | | ✓ | ✓ |
| Version-specific GET 403, direct and through Delivery_Host | 11.15 | | ✓ | ✓ |
| Delivery_Host published key: 200, type, `Cache-Control`, size, `cf-ray`, no `x-amz-*`, disposition on the resume, not `text/html`, not empty, not `HIT` | 11.8, 11.11, 11.12 | | ✓ | ✓ |
| Delivery_Host Canary_Object exactly 403 with an S3 `AccessDenied` body that does not name the bucket | 11.10, 6.5 | | ✓ | ✓ |
| Scope statement printed | 11.16 | ✓ | ✓ | ✓ |

The retained-object rows are supplementary: they keep the interim state's positive behavior under test, and they flip to refusals in the `post-lockdown` expectation set. A non-zero exit halts the sequence (R11.9).

#### Source: `nat.py`

```python
#!/usr/bin/env python3
"""Negative_Access_Test (Requirement 11). Python 3.9+ standard library only. Unsigned requests only."""
import argparse, datetime, hashlib, ipaddress, json, os, sys, urllib.error, urllib.parse, urllib.request, uuid

LEGACY = "https://s3.us-west-2.amazonaws.com/crgomez.com"          # path-style: dotted name
CONTENT = "https://crgomez-content.s3.us-west-2.amazonaws.com"     # virtual-hosted, dot-free
CANARY_KEY = "docs/access-canary.txt"
RETAINED = {"crgomez-security-engineer.pdf": ("application/pdf", 482437),
            "hero-banner.png": ("image/png", 1112252),
            "amplify.png": ("image/png", 15651)}
UNREFERENCED = ["unpublished-variant-a.pdf", "crgomez-seceng-ir.pdf",
                "IMG.png", "city.png", "patern.png", "snapseed.png"]
DELETED_COUNT = 5                                                  # Requirement 2 criterion 3
PHASES = ("post-phase0", "post-repoint", "post-lockdown")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None  # a 3xx surfaces as HTTPError and is asserted like any other status


OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect)


def credential_sources():
    found = [k for k in os.environ if k.startswith(("AWS_", "CLOUDFLARE_", "CF_API"))]
    for p in ("~/.aws/credentials", "~/.aws/config"):
        if os.path.exists(os.path.expanduser(p)):
            found.append(p)
    return found


def get(url):
    """One unsigned GET: 10 s timeout, at most 2 retries and only on transport failure."""
    req = urllib.request.Request(url, headers={"User-Agent": "crgomez-nat/1"})
    err = None
    for _ in range(3):
        try:
            with OPENER.open(req, timeout=10) as r:
                return r.status, {k.lower(): v for k, v in r.headers.items()}, r.read()
        except urllib.error.HTTPError as e:            # an HTTP status is never retried
            return e.code, {k.lower(): v for k, v in e.headers.items()}, e.read()
        except (urllib.error.URLError, OSError) as e:  # transport failure: retry
            err = repr(e)
    return None, {}, (err or "").encode()


def q(key):
    return urllib.parse.quote(key, safe="/")


def qv(version_id):
    return urllib.parse.quote(version_id, safe="")      # version IDs can hold "+", "/", "="


class Run:
    def __init__(self, label, nonce):
        self.label, self.nonce, self.results = label, nonce, []

    def record(self, name, url, ok, status, headers, body, note=""):
        self.results.append({"assertion": name, "url": url, "pass": ok, "status": status,
                             "content_type": headers.get("content-type"),
                             "body_length": len(body), "note": note})

    def check(self, name, ok, note=""):
        self.results.append({"assertion": name, "pass": bool(ok), "note": note})

    def refused(self, name, url, listing_marker=None):
        """Exactly 403. A 404 means the caller holds anonymous list permission."""
        status, h, body = get(url)
        ok = status == 403
        note = "404: anonymous list permission remains" if status == 404 else ""
        if listing_marker and listing_marker.encode() in body:
            ok, note = False, "listing body returned"
        self.record(name, url, ok, status, h, body, note)

    def delivered(self, name, url, ctype, size, cache_control=None, disposition=False, edge=True):
        status, h, body = get(url)
        problems = []
        if status != 200: problems.append("status")
        if (h.get("content-type") or "").startswith("text/html"): problems.append("text/html")
        if len(body) == 0 or len(body) != size: problems.append("length")
        if h.get("content-type") != ctype: problems.append("content-type")
        if cache_control is not None and h.get("cache-control") != cache_control: problems.append("cache-control")
        if disposition and "content-disposition" not in h: problems.append("content-disposition")
        if edge:
            if "cf-ray" not in h: problems.append("no cf-ray")
            if "x-amz-request-id" in h or "x-amz-id-2" in h: problems.append("x-amz header present")
            if h.get("cf-cache-status", "").upper() == "HIT": problems.append("cf-cache-status HIT")
        self.record(name, url, not problems, status, h, body, ",".join(problems))

    def edge_refused(self, name, url):
        """Exactly 403 decided by S3: a Cloudflare WAF or challenge 403 page does not count."""
        status, h, body = get(url)
        problems = [] if status == 403 else ["status"]
        if b"<Code>AccessDenied</Code>" not in body: problems.append("not an S3 AccessDenied body")
        if b"crgomez-content" in body: problems.append("body names the bucket")
        if h.get("cf-cache-status", "").upper() == "HIT": problems.append("cf-cache-status HIT")
        if "cf-ray" not in h: problems.append("no cf-ray")
        self.record(name, url, not problems, status, h, body, ",".join(problems))


def valid_versions(entries):
    return [v for v in entries
            if isinstance(v, dict) and str(v.get("key") or "").strip() and str(v.get("version_id") or "").strip()]


def legacy_checks(run, phase, inputs):
    run.refused("R11.2 legacy ListBucket", f"{LEGACY}?list-type=2", "<ListBucketResult")
    run.refused("R11.3 legacy ListBucketVersions", f"{LEGACY}?versions", "<ListVersionsResult")
    for key in UNREFERENCED:
        run.refused(f"R11.4 legacy GetObject {key}", f"{LEGACY}/{q(key)}")
    deleted = inputs.get("legacy_deleted_noncurrent") or []
    pre = inputs.get("legacy_preexisting_noncurrent") or []
    run.check("R11.5 input: exactly 5 deleted-object versions, none empty",
              len(deleted) == DELETED_COUNT and len(valid_versions(deleted)) == DELETED_COUNT,
              f"entries={len(deleted)} valid={len(valid_versions(deleted))}")
    run.check("R11.13 input: at least 1 pre-existing version, none empty",
              len(pre) >= 1 and len(valid_versions(pre)) == len(pre),
              f"entries={len(pre)} valid={len(valid_versions(pre))}")
    for label, entries in (("R11.5", deleted), ("R11.13", pre)):
        for v in valid_versions(entries):
            run.refused(f"{label} legacy version {v['key']}",
                        f"{LEGACY}/{q(v['key'])}?versionId={qv(v['version_id'])}")
    for key, (ctype, size) in RETAINED.items():
        url = f"{LEGACY}/{q(key)}"
        if phase == "post-lockdown":                       # R8.4 / R11.9 locked expectation set
            run.refused(f"R8.4 legacy GetObject {key}", url)
        else:                                              # interim: Site still depends on these
            run.delivered(f"R1.6 legacy interim GetObject {key}", url, ctype, size, edge=False)


def content_checks(run, docs, allowlist, inputs, host):
    run.refused("R11.6 content ListBucket", f"{CONTENT}/?list-type=2", "<ListBucketResult")
    run.refused("R11.14 content ListBucketVersions", f"{CONTENT}/?versions", "<ListVersionsResult")
    status, _, body = get("https://checkip.amazonaws.com/")
    src = body.decode(errors="replace").strip() if status == 200 else ""
    try:
        addr = ipaddress.IPv4Address(src)                  # IPv6 or garbage raises
        inside, note = any(addr in n for n in allowlist), ""
    except ValueError:
        addr, inside, note = None, True, "source address is not a readable IPv4 address"
    run.results.append({"assertion": "R11.7 source address outside allowlist",
                        "pass": addr is not None and not inside, "source_address": src, "note": note})
    n = run.nonce
    versions = inputs.get("content_current_versions") or {}
    for d in docs:
        key = d["key"]
        run.refused(f"R11.7 direct GetObject {key}", f"{CONTENT}/{q(key)}")
        vid = str(versions.get(key) or "").strip()
        run.check(f"R11.15 input: current version ID recorded for {key}", bool(vid))
        if vid:
            run.refused(f"R11.15 direct version {key}", f"{CONTENT}/{q(key)}?versionId={qv(vid)}")
            run.edge_refused(f"R11.15 edge version {key}",
                             f"https://{host}/{q(key)}?versionId={qv(vid)}&nat={n}")
        run.delivered(f"R11.8 edge GetObject {key}", f"https://{host}/{q(key)}?nat={n}",
                      d["content_type"], d["size_bytes"], d["cache_control"],
                      disposition="content_disposition" in d)
    run.edge_refused("R11.10 edge canary", f"https://{host}/{CANARY_KEY}?nat={n}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--phase", choices=PHASES, required=True)
    ap.add_argument("--run-label", required=True)
    ap.add_argument("--repo", required=True, help="local clone of crgomez/AmplifyAppResume")
    ap.add_argument("--inputs", required=True, help="private Operator Records file with version IDs")
    ap.add_argument("--out", required=True, help="private report path (contains source address)")
    a = ap.parse_args()

    found = credential_sources()
    if found:
        sys.exit(f"refusing to run: credential sources visible: {found}")

    inputs = json.load(open(a.inputs))
    run = Run(a.run_label, uuid.uuid4().hex)
    started = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    legacy_checks(run, a.phase, inputs)
    if a.phase != "post-phase0":                           # R11.9: Content_Bucket does not exist yet
        pub = json.load(open(os.path.join(a.repo, "tf-files/published-documents.json")))
        cf = json.load(open(os.path.join(a.repo, "tf-files/cloudflare-ipv4.json")))["prefixes"]
        content_checks(run, pub["documents"], [ipaddress.ip_network(p) for p in cf], inputs,
                       pub["delivery_host"])

    failed = [r for r in run.results if not r["pass"]]
    report = {"run_label": a.run_label, "phase": a.phase, "started_utc": started,
              "nonce": run.nonce, "results": run.results, "failed": len(failed),
              "scope_statement": ("Refusals were observed from one non-Cloudflare source address; "
                                  "they do not demonstrate the full extent of Cloudflare_Range_Allowlist. "
                                  "Allowlist correctness rests on the rendered-policy inspection "
                                  "(Requirement 5 criteria 8 and 13). Archive integrity of the recorded "
                                  "versions is checked by the authenticated Owner_Access_Check.")}
    blob = json.dumps(report, indent=2).encode()
    with open(a.out, "wb") as f:
        f.write(blob)
    print(f"{a.run_label} {a.phase} started={started} assertions={len(run.results)} "
          f"failed={len(failed)} report_sha256={hashlib.sha256(blob).hexdigest()}")
    print(report["scope_statement"])
    for r in failed:
        print(f"FAIL {r['assertion']} status={r.get('status')} {r.get('note', '')}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
```

Changes from the reviewed version: the input lists are counted before they are iterated (exactly 5 deleted-object versions, at least 1 pre-existing version) and every version ID must be non-empty, so an empty or short inputs file fails instead of passing with nothing checked; version IDs are encoded with `quote(…, safe="")`; the source address is parsed with `ipaddress.IPv4Address`, so an IPv6 or unreadable address fails the R11.7 assertion; `edge_refused()` requires the S3 `<Code>AccessDenied</Code>` body and rejects a body naming the bucket, so a Cloudflare WAF or bot-challenge 403 page cannot pass as an origin refusal; and the unreachable 404 archive-integrity branch is removed in favor of the authenticated archive check below (open item A-14).

During design the revised script was compiled under Python 3, and its assertion logic was checked against stubbed responses: an empty deleted-version list, an IPv6 source address, a Cloudflare HTML 403 on the canary, an S3 `AccessDenied` 403 on a version-specific Edge request, and version IDs containing `+`, `/`, and `=` (encoded as `%2B`, `%2F`, `%3D`). The earlier version's credential-guard check (it refused to run with `AWS_PROFILE` set and `~/.aws` present) still applies, because that code is unchanged. It has not been run against live endpoints, because the legacy assertions would download objects that are still public today.

#### Owner_Access_Check (Requirement 11 criteria 17-19)

Runs with owner credentials through `lib.sh`, separately from the Negative_Access_Test. Mode `archive` runs with every Negative_Access_Test run, including `post-phase0`; mode `full` adds the Canary_Object checks from CU-A4 on. The temporary directory is removed on exit by a `trap`, every call carries the region through `P`, and the presigned URL is held in a shell variable only and never printed or logged.

```bash
#!/bin/bash
# Owner_Access_Check (Requirement 11 criteria 17-19) and archive integrity (open item A-14).
# Usage: bash ~/crgomez-ops/nat/owner_access_check.sh archive|full
#   archive: every recorded Legacy_Bucket noncurrent version still exists (from post-phase0 on)
#   full:    archive, plus owner GetObject and presigned GET of the Canary_Object (from CU-A4 on)
. ~/crgomez-ops/lib.sh
MODE=${1:?usage: owner_access_check.sh archive|full}
INPUTS=~/crgomez-ops/records/nat-inputs.json
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
rc=0

# Archive integrity: authenticated head-object per recorded version. Keys are printed; version IDs are not.
/usr/bin/python3 - "$INPUTS" > "$W/versions.tsv" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
deleted = d.get("legacy_deleted_noncurrent") or []
pre = d.get("legacy_preexisting_noncurrent") or []
if len(deleted) != 5 or len(pre) < 1:
    sys.exit(f"input counts wrong: deleted={len(deleted)} preexisting={len(pre)}")
for v in deleted + pre:
    if not v.get("key") or not v.get("version_id"):
        sys.exit("empty key or version_id in inputs")
    print(f"{v['key']}\t{v['version_id']}")
PY
while IFS=$'\t' read -r key vid; do
  if aws s3api head-object --bucket crgomez.com --key "$key" --version-id "$vid" "${P[@]}" --output json > /dev/null 2>&1; then
    echo "PASS archive version exists: $key"
  else
    echo "FAIL archive-integrity: recorded version of $key not found"; rc=1
  fi
done < "$W/versions.tsv"

if [ "$MODE" = "full" ]; then
  B=crgomez-content K=docs/access-canary.txt
  EXPECTED=$(aws s3api head-object --bucket "$B" --key "$K" "${P[@]}" --query ContentLength --output text)
  aws s3api get-object --bucket "$B" --key "$K" "${P[@]}" --output json "$W/canary" > /dev/null   # SDK raises on non-200
  n=$(wc -c < "$W/canary" | tr -d ' ')
  if [ "$n" = "$EXPECTED" ]; then echo "PASS owner GetObject, $n bytes"; else echo "FAIL owner GetObject length $n != $EXPECTED"; rc=1; fi
  URL=$(aws s3 presign "s3://$B/$K" "${P[@]}" --expires-in 300)
  R=$(curl -s -o "$W/canary-presigned" --max-time 10 -w '%{http_code} %{size_download}' "$URL") || R="curl-error $?"
  unset URL
  if [ "$R" = "200 $EXPECTED" ]; then echo "PASS presigned GET, $EXPECTED bytes"; else echo "FAIL presigned GET: $R"; rc=1; fi
elif [ "$MODE" != "archive" ]; then
  echo "usage: owner_access_check.sh archive|full"; exit 2
fi
exit "$rc"
```

A canary failure is treated as a Deny-scoping failure and halts the sequence at the current Change_Unit (R11.19). An archive-integrity failure halts the sequence as a Requirement 11 failure and is investigated against the Requirement 2 criterion 6 retention rule.

### Spacelift Free-plan verdicts

Requirement 15 criterion 27 asks for each capability to be verified in the UI and recorded (Run Log RL-FREE). The documentation verdicts:

| Capability | Documentation verdict | Source | Notes |
| --- | --- | --- | --- |
| Native AWS integration with separate read and write attachments | Available | [Pricing](https://spacelift.io/pricing) lists credential-less cloud integration and cloud integrations under Free; read/write semantics in [Cloud integrations](https://spacelift.io/blog/spacelift-cloud-integrations) | The separate "OIDC integrations" line under Starter is a different feature |
| Stack dependencies | Available | Pricing lists Dependencies under Free | |
| Spacelift-managed state | Available, not tier-listed | [State management](https://docs.spacelift.io/vendors/terraform/state-management) states no plan restriction | Choice only at stack creation |
| Contexts with secret variables | Available, not tier-listed | Core feature, no plan restriction found | Confirm in UI |
| Disabled autodeploy | Available | Stack setting ([stack settings](https://docs.spacelift.io/concepts/stack/stack-settings)) | Off by default |
| No Proposed_Runs for fork pull requests | Available as the default behavior | [Push policy, Allow forks](https://docs.spacelift.io/concepts/policy/push-policy) | Changing it needs a push policy (paid); no change is wanted |

No capability is paid-only, so Requirement 15 criterion 28 records no blocker, subject to the UI check. Related paid-only features this design avoids: push policies (including `notify` for ignored pushes, which drives the tf-gate design), targeted replan (Business), and autoretry (private workers only).

UI check (RL-FREE-001, 2026-11-28): all six capabilities available; proceed. Limits found later on the Free tier (DV-12), none of them a criterion 27 capability: Spacelift tasks are unavailable; listing ignored runs is unavailable; there is no plan-JSON export on any tier (DV-9).

## Data Models

### `tf-files/published-documents.json`

The single source for the Published_Document list. Terraform reads `documents[].key`; the Synthetic_Check and the Negative_Access_Test read every field.

```json
{
  "delivery_host": "field.crgomez.com",
  "documents": [
    {
      "key": "docs/resume.pdf",
      "content_type": "application/pdf",
      "cache_control": "max-age=3600",
      "content_disposition": "inline; filename=\"carlos-gomez-resume.pdf\"",
      "size_bytes": 221604
    },
    { "key": "img/hero-banner.png", "content_type": "image/png", "cache_control": "max-age=604800", "size_bytes": 1112252 },
    { "key": "img/favicon.png", "content_type": "image/png", "cache_control": "max-age=604800", "size_bytes": 15651 }
  ]
}
```

Constraints: 1 to 50 documents; `key` matches `^(docs|img)/[a-z0-9-]+(/[a-z0-9-]+)*\.[a-z0-9]+$`, at most 128 characters, unique, with no date, version, or source-filename component (Requirement 14 criterion 4); the Canary_Object never appears (Requirement 4 criterion 11).

### `tf-files/cloudflare-ipv4.json`

Cloudflare_Range_Allowlist (Requirement 5 criterion 4). Changed only by a reviewed Change_Unit.

```json
{
  "source": "https://www.cloudflare.com/ips-v4",
  "prefixes": [
    "103.21.244.0/22", "103.22.200.0/22", "103.31.4.0/22", "104.16.0.0/13", "104.24.0.0/14",
    "108.162.192.0/18", "131.0.72.0/22", "141.101.64.0/18", "162.158.0.0/15", "172.64.0.0/13",
    "173.245.48.0/20", "188.114.96.0/20", "190.93.240.0/20", "197.234.240.0/22", "198.41.128.0/17"
  ]
}
```

Constraints: non-empty; every entry an IPv4 CIDR with prefix length 8 or more; no IPv6 entry (Requirement 5 criteria 3 and 11).

### Negative_Access_Test inputs (private, Operator Records)

```json
{
  "legacy_deleted_noncurrent": [ { "key": "patern.png", "version_id": "<from R2.3 record>" } ],
  "legacy_preexisting_noncurrent": [ { "key": "<key>", "version_id": "<from R2.8 record>" } ],
  "content_current_versions": { "docs/resume.pdf": "<id>", "img/hero-banner.png": "<id>", "img/favicon.png": "<id>" }
}
```

`85-record.sh` writes the file. `legacy_deleted_noncurrent` holds exactly five entries after Phase 0 and `legacy_preexisting_noncurrent` at least one; the Negative_Access_Test and the Owner_Access_Check both fail on other counts or on an empty key or version ID. `content_current_versions` is filled after P2-2 from the `version_id` values that `put.sh` logs, and updated at each publish.

### `tf-files/spacelift-iam.json`

The single source for the integration roles (O-13, task 7.6). `iam_spacelift.tf` reads it with `jsondecode(file())`; `render-iam.py` reads the same file to produce the bootstrap documents. It holds no account ID, Spacelift principal, or External ID.

```json
{
  "plan_role": "spacelift-crgomez-plan",
  "apply_role": "spacelift-crgomez-apply",
  "plan_policy_name": "terraform-aws-plan",
  "apply_policy_name": "terraform-aws-apply",
  "managed_buckets": ["crgomez.com", "crgomez-content", "crgomez-content-logs", "crgomez.com-state"],
  "s3_bucket_read_actions": [
    "s3:GetAccelerateConfiguration", "s3:GetBucketAcl", "s3:GetBucketCORS",
    "s3:GetBucketLocation", "s3:GetBucketLogging", "s3:GetBucketObjectLockConfiguration",
    "s3:GetBucketOwnershipControls", "s3:GetBucketPolicy", "s3:GetBucketPublicAccessBlock",
    "s3:GetBucketRequestPayment", "s3:GetBucketTagging", "s3:GetBucketVersioning",
    "s3:GetBucketWebsite", "s3:GetEncryptionConfiguration", "s3:GetLifecycleConfiguration",
    "s3:GetReplicationConfiguration", "s3:ListBucket"
  ],
  "s3_bucket_write_actions": [
    "s3:CreateBucket", "s3:DeleteBucketPolicy", "s3:PutBucketAcl", "s3:PutBucketLogging",
    "s3:PutBucketOwnershipControls", "s3:PutBucketPolicy", "s3:PutBucketPublicAccessBlock",
    "s3:PutBucketVersioning", "s3:PutEncryptionConfiguration", "s3:PutLifecycleConfiguration"
  ],
  "iam_read_actions": ["iam:GetRole", "iam:GetRolePolicy", "iam:ListAttachedRolePolicies", "iam:ListRolePolicies"]
}
```

Constraints: role and policy names equal the literal IDs in `imports.tf`; `managed_buckets` equals the three bucket names in `var.tf` plus Legacy_State_Bucket `crgomez.com-state`, which CU-A6 declares as a literal in `s3_state_retention.tf` (D-4); no action ends in `*`. A change to this file changes both role policies, so it is applied out of band first under Requirement 15 criterion 11. The block above equals `tf-files/spacelift-iam.json` on `master` after CU-A6.

### `~/crgomez-ops/config.env` (private, Operator workstation)

Four shell assignments: `AWS_PROFILE_NAME`, `AWS_REGION=us-west-2`, `EXPECTED_ACCOUNT_ID` (12 digits), `EXPECTED_CANONICAL_ID` (64 hex characters). Mode `0600`. `records/config-confirmed.txt` holds the SHA-256 of the confirmed file and the UTC confirmation time; `lib.sh` refuses to run when the hash differs.

### Object inventory and URL mapping (Requirement 8)

The final lockdown changes the old URLs in two different ways. Two objects are **relocated**: same content under a new URL. One reference is **superseded**: the new URL serves a different, newer document.

| Old URL (`https://s3.us-west-2.amazonaws.com/crgomez.com/…`) | New URL | Kind | Content |
| --- | --- | --- | --- |
| `hero-banner.png` (`?v=2` in `index.html`) | `https://field.crgomez.com/img/hero-banner.png` | Relocation | Same bytes, 1112252 |
| `amplify.png` | `https://field.crgomez.com/img/favicon.png` | Relocation | Same bytes, 15651 |
| `crgomez-security-engineer.pdf` | `https://field.crgomez.com/docs/resume.pdf` | Supersession | Different document: `crgomez-seceng-ir.pdf` (2026-01-31, 221604 bytes) replaces the 2025-11-02 document (482437 bytes) |

Disposition of every Legacy_Bucket object:

| Object | Disposition | After CU-A5 |
| --- | --- | --- |
| `crgomez-security-engineer.pdf` | Retained, then unreachable (Requirement 1 criterion 10) | Private archive |
| `hero-banner.png`, `amplify.png` | Retained, copied to Content_Bucket | Private archive |
| `crgomez-seceng-ir.pdf` | Retained; Published_Resume source | Private archive |
| `unpublished-variant-a.pdf`, `IMG.png`, `city.png`, `patern.png`, `snapseed.png` | Soft-deleted (delete marker; prior version kept at least 90 days) | Private archive |

### Run Log record types

The record schemas are the templates in [Appendix A](#appendix-a-run-log).

## Error Handling

When a gate fails, the sequence halts at that step and no later step begins (Requirement 16 criterion 14). The named criteria take precedence over the generic revert.

| Step | Failure | Response | Authority |
| --- | --- | --- | --- |
| Any Operator script | `config.env` missing or changed since the owner confirmed it, or the live account differs from `EXPECTED_ACCOUNT_ID` | `lib.sh` aborts before any AWS mutation; re-run task 1.6 and get a fresh confirmation | O-13 |
| P0 lockdown | Retained_Object verification fails at any point | `90-restore.sh`: delete PAB, poll until it is gone (at most 10 attempts, 2 s apart), restore baseline policy and ACL; re-verify; fill in RL-RESTORE | R1.7 |
| P0 lockdown | The bucket or a Retained_Object reports an owner other than `EXPECTED_CANONICAL_ID` | Stop before any mutation | R1.5 |
| P0 deletions | Version ID for the probe is empty or `None` | Stop before the remaining deletes; investigate the listing | R2.7 |
| P0 deletions | Version-specific anonymous read not 403 | No further deletes; leave markers; record the safety-argument failure | R2.7 |
| P0 | First Negative_Access_Test or the `archive` Owner_Access_Check exits non-zero | Halt; investigate; repeat P0 steps until it passes | R11.9, R16.4, A-14 |
| P1-1 | A Free-plan capability is unavailable | Stop before migrating any state; record which capability | R15.28 |
| CU-A1, CU-A2, CU-C1 | Plan shows any change | Confirm no tracked run; old backend stays authoritative; resolve (see CU-A1 note); for imports, any change blocks acceptance | R15.17, R13.4 |
| CU-A1, CU-A2 | Run finishes as a no-op, so moves or imports are not persisted | Trigger with force apply, "This run only"; confirm the next plan shows no pending move or import. Not needed in Phase 1: Spacelift counted the move and the imports as changes (R-7 resolved) | R-7 |
| CU-C1 (state by import, DV-1) | Plan shows anything other than 1 to import, 0 to add, 0 to change, 0 to destroy, or an attribute diff on the imported ruleset | Confirm no tracked run; resolve the declaration or the import ID before retrying; the live ruleset is untouched until an apply | R15.17, R15.30 |
| A merge that Spacelift should ignore | A tracked or proposed run starts for a commit with no file under the project root | Discard the run; listing ignored runs is unavailable on the Free tier, so the check is that the stack's tracked commit did not move and no run or check run exists for the merge commit (DV-12) | R15.3 |
| Any AWS_Stack plan | Proposes a change to Plan_Role, Apply_Role, or a trust policy | Discard; apply out of band with owner credentials; next plan zero for those resources | R15.11 |
| CU-A3 | Bucket name taken | New dot-free name everywhere before continuing | R3.11 |
| CU-A3 | PAB read-back not four `true`, logging read-back mismatch, or TLS failure on the virtual-hosted endpoint | Revert CU-A3 | R16.14 |
| P2-2 | Size, checksum, or metadata mismatch | Re-upload with explicit metadata; record; migration incomplete until it passes | R4.8 |
| CU-A4 | Allowlist entry broader than `/8` | Plan precondition fails; if bypassed, S3 rejects the apply. `BlockPublicPolicy` stays `true` | R5.11 |
| CU-A4 | Allow and `NotResource` sets differ | Cannot occur by construction; the precondition (which selects only Deny statements that carry `NotResource`, DV-8) and the rendered-policy check block the apply | R5.13 |
| CU-A4 | Plan JSON needed for the inspection is not exportable from Spacelift | Rebuild it from the run's planned resource changes, or print it from a temporary `after_plan` hook on one Proposed_Run; do not merge before task 11.3 passes (DV-9) | R13.10, R13.13 |
| CU-C2 pre-check | Origin certificate expired or not covering a name (task 12.3) | Halt before the CU-C2 merge; replace the origin certificate (customer ACM certificate plus CU-C2a, DV-11) and re-run the pre-check | R6.15, R16.11, R16.16 |
| CU-A4 | Owner_Access_Check fails | Treat as Deny-scoping failure; halt; revert CU-A4 | R11.19 |
| CU-A6 | Plan shows anything other than 4 to import, 1 to add, 0 to change, 0 to destroy, or any change to a role policy | Confirm no tracked run; fix the declaration, or apply the role change out of band first (D-4) | R13.4, R15.11 |
| CU-A6 and any Change_Unit with `import` blocks, after apply | Rollback needed | Never a plain revert, which would plan the destruction of the imported resources; deliver a forward Change_Unit (for CU-A6, `status = "Disabled"` on `expire-legacy-state`, before 2026-12-29 to keep the current version) | R15.19, R16.16 |
| Task 19.1 | Completion check still reports versions or delete markers | Not a failure while Lifecycle runs; re-run the check after the expected dates and keep task 19.1 open until it reports zero of both | R15.19 |
| CU-C2 | `www` or apex returns 526 | Revert CU-C2; set the recorded mode in the dashboard; `www` 200 before any later merge | R6.16 |
| CU-C3 | Purge-and-retrieve or `cf-ray` check fails | Revert CU-C3; Site still points at Legacy_Bucket, so visitors are unaffected | R5.14, R6.6, R16.14 |
| CU-C3 | Origin returns 403 for a published key | Check allowlist drift (R5.10) and the Cloud Connector host; a 4xx is never cached, so a fix needs no purge | R6.9 |
| CU-S1 | Repointed URL not 200, `text/html`, or no `cf-ray` | Revert CU-S1 | R7.6, R16.14 |
| Window and CU-A5 | Any repointed URL fails before lockdown completes | Revert CU-S1 and confirm the Amplify redeploy; then, if CU-A5 applied, revert it (PAB flags back to `false` before the interim policy, enforced by `depends_on`); confirm Retained_Objects return 200; record | R8.5 |
| Publish | Upload missing `Cache-Control` or `Content-Disposition` | Re-upload with all metadata; purge again | R9.8 |
| Publish | Delivery_Host verification fails after 3 attempts over 5 minutes | Record failure; roll back to the recorded version; purge | R9.5, R9.9 |
| Range_Drift_Workflow | Fetch fails, non-200, empty, or any invalid line | Run ends failed; no change proposed | R5.17 |
| Synthetic_Check | Any assertion fails | Run ends failed | R10.10 |
| Logging | No log record 24 hours after a purged request | Treat as a logging configuration failure | R10.4 |
| Log review | Non-Cloudflare source with a 2xx | Record key, address, status, timestamp; treat as an Edge bypass | R10.6 |

While halted, the Operator records the halted step and start date in Run Log RL-HALT and reviews it at least every 14 days (Requirement 16 criterion 15). The Phase 0 interim state of Legacy_Bucket (`BlockPublicPolicy` and `RestrictPublicBuckets` `false`, public `s3:GetObject` on the three Retained_Objects keys) persists until CU-A5.

Log review helper for Requirement 10 criteria 5 and 6 (Operator workstation, owner credentials, output private):

`records/paths.txt` (written by task 1.1) holds shell assignments `AMPLIFY_REPO=<path>` and `CF_REPO=<path>`, so no script hardcodes a clone location.

```bash
#!/bin/bash
. ~/crgomez-ops/lib.sh
. ~/crgomez-ops/records/paths.txt
REC=~/crgomez-ops/records
L="$REC/logs-$(date -u +%Y%m)"
aws s3 sync s3://crgomez-content-logs/crgomez-content/ "$L/" "${P[@]}" --only-show-errors
python3 - "$L" "$AMPLIFY_REPO/tf-files/cloudflare-ipv4.json" <<'PY'
import ipaddress, json, os, re, sys
nets = [ipaddress.ip_network(p) for p in json.load(open(sys.argv[2]))["prefixes"]]
rx = re.compile(r'^\S+ \S+ \[([^\]]+)\] (\S+) \S+ \S+ (\S+) (\S+) "[^"]*" (\d{3}|-) ')
for root, _, files in os.walk(sys.argv[1]):
    for f in files:
        for line in open(os.path.join(root, f), errors="replace"):
            m = rx.match(line)
            if not m: continue
            ts, ip, op, key, status = m.groups()
            try: inside = any(ipaddress.ip_address(ip) in n for n in nets)
            except ValueError: inside = False
            if not inside and status.startswith("2"):
                print(ts, ip, op, key, status)          # R10.6 evidence of an Edge bypass
PY
```

The helper prints every 2xx record from outside the allowlist, so signed requests also appear: the owner's CLI reads and uploads, the Spacelift role reads, and the Resource Explorer service role. The record's requester field separates them; only an anonymous (`-`) requester with a 2xx is evidence of an Edge bypass. The first review found 169 such signed records and no anonymous one (RL-LOGS-001). The first recurring review under task 19.2, on 2026-12-20, found 57, all signed and none anonymous (RL-LOGS-002); the next is due by 2027-01-19.

## Testing Strategy

### Why there is no Correctness Properties section

Property-based testing does not fit this feature. The deliverables are declarative Terraform for S3, IAM, and Cloudflare; one-time CLI procedures; and HTTP authorization behavior decided by AWS and Cloudflare. None of these is a pure function of generated input owned by this codebase. Running 100 generated iterations against S3 or Cloudflare would test the vendors' services at real cost, and the meaningful input space (which key, which source address, which version) is small and enumerable. The design therefore uses example-based acceptance tests, static checks, and plan review, and it omits the Correctness Properties section.

### Test layers

| Layer | What it checks | When | Requirements |
| --- | --- | --- | --- |
| `terraform validate` under 1.5.7 | Syntax and schema with the pinned providers. Both prototype configurations pass with `aws` 6.73.0 and `cloudflare` 4.52.10 | Every Proposed_Run | 13.2 |
| Plan-time preconditions | Key count, key shape, duplicates, Canary_Object exclusion, allowlist IPv4 and `/8` bound, Allow and `NotResource` sets equal on the rendered JSON | Every AWS_Stack plan | 4.11, 5.1, 5.3, 5.11, 5.13, 14.4 |
| Plan review | Zero-change gates; rendered policy has exactly the intended keys, equal Allow and `NotResource` sets, 15 prefixes equal to the committed file, no IPv6 | CU-A1, CU-A2, CU-C1; CU-A4 and every policy change | 5.8, 5.13, 13.4, 16.5, 16.7, 16.8 |
| Scanner_Gate | checkov and trivy against `tf-files/` and against the CU-A4 plan JSON (rebuilt from Spacelift's planned changes, DV-9) | CU-A3, CU-A4, CU-A5, CU-A6 | 13.6-13.11, 13.13 |
| Workflow stub tests | `tf-gate` run script against a stubbed `gh` (12, 16, then 22 cases) | CU-G1, CU-G2, CU-G3 | 15.23-15.25 |
| Amplify publish probe | 8 Site files 200 with git bytes; repository paths 404, on both domains | CU-R8 | 15.4 |
| Read-backs | PAB, logging, policy, metadata, SSL mode | After each apply or upload | 3.3, 3.7, 4.7, 5.9, 6.6, 8.3 |
| Negative_Access_Test | Anonymous authorization outcomes | After P0, after CU-S1, after CU-A5 | 11 |
| Owner_Access_Check | `archive`: every recorded Legacy_Bucket version exists; `full`: also owner and presigned access to the Canary_Object | `archive` with every NAT run from P0; `full` at CU-A4 and every later NAT run | 11.5, 11.13 (A-14), 11.17-11.19 |
| Operator script gates | `bash -n` on every script; stubbed checks of the capture-then-branch gates (`50-acl.sh` exits 0 on a clean ACL and 1 on a group grant) and of `verify.sh` parsing and curl-error logging | Before Phase 0 (tasks 1.3 to 1.6) | 1.1, 1.6, 2.7 |
| Delivery verification | Purge-and-retrieve; `cf-ray`; no `x-amz-*`; strict mode | CU-C3 and later delivery changes | 5.14, 6.6 |
| Site verification | Seven references, deployed HTML, served assets, social previews | CU-S1 | 7.5-7.9 |
| Branch protection tests | Two test pull requests | P1-5 | 15.25 |
| Scheduled checks | Range drift, Synthetic_Check | Daily after CU-A4 (Synthetic after enablement) | 5.15-5.19, 10.9-10.11 |
| CloudTrail evidence | Apply identity | First AWS_Stack apply after Phase 1 | 15.29 |

### Scanner_Gate observed and predicted results

Design-time runs used checkov 3.4.5 and trivy 0.76.2 against a prototype of the planned `tf-files/` (the declarations in this document) in two states. These are observed results on static configuration, not on plan JSON.

| State | checkov | trivy |
| --- | --- | --- |
| Interim (after CU-A4, before CU-A5) | 103 passed, 2 failed: `CKV_AWS_54`, `CKV_AWS_56` on `aws_s3_bucket_public_access_block.legacy` | `AWS-0087`, `AWS-0093` on the Legacy PAB; `AWS-0089`, `AWS-0132`, `AWS-0320` on Legacy_Bucket; `AWS-0132` on Content_Bucket SSE |
| Final (after CU-A5) | 94 passed, 0 failed | `AWS-0089`, `AWS-0132`, `AWS-0320` on Legacy_Bucket; `AWS-0132` on Content_Bucket SSE |

Interpretation:

- The final state meets the gate: zero findings for `CKV_AWS_283`, `AWS-0086`, `AWS-0087`, `AWS-0091`, `AWS-0092`, `AWS-0093`, `AWS-0094`, and every other finding is in the permitted set (Requirement 13 criteria 6 and 7).
- The interim state fails the required-zero list by design, because Requirement 1 criterion 2 mandates `BlockPublicPolicy` and `RestrictPublicBuckets` `false` until the final lockdown. The gate is therefore evaluated on the CU-A5 configuration. Interim findings are recorded with an expiry of CU-A5 under Requirement 13 criterion 9 (open item A-7).
- `CKV_AWS_300` fired on the first prototype because the Log_Bucket rules were prefix-scoped; the bucket-wide abort rule (O-10) remediates it.
- `CKV_AWS_283` did not fire on the static Content_Bucket policy. Requirement 13 criterion 10 still requires running checkov against the **planned** policy: `terraform show -json` of the CU-A4 plan, run as a Spacelift task or from the plan JSON downloaded from the run. If it fires, criterion 11 adds it to the permitted set scoped to the Content_Bucket policy.
- Checks predicted but not observed in these versions: KMS (`CKV_AWS_145`), cross-region replication (`CKV_AWS_144`), event notifications (`CKV2_AWS_62`), access logging (`CKV_AWS_18`, and `AWS-0089` on Log_Bucket). If a scanner version used at CU-A3 raises any of them, the proposed handling is:

| Check | Scope | Proposed handling and one-line reason |
| --- | --- | --- |
| `CKV_AWS_145`, `AWS-0132` | Content_Bucket, Log_Bucket | Accept: SSE-S3 is required by Requirement 3 criteria 5 and 6; a customer-managed key adds cost and a key policy for public documents and log records |
| `CKV_AWS_144` | Content_Bucket, Log_Bucket | Accept: the published content is reproducible from Legacy_Bucket and Operator Records; a second region doubles cost for no availability requirement |
| `CKV2_AWS_62` | Content_Bucket, Log_Bucket | Accept: no consumer exists for object events; the Synthetic_Check covers delivery |
| `CKV_AWS_18`, `AWS-0089` | Log_Bucket | Accept (decision D-2): logging the log bucket needs a further log bucket |
| `CKV_AWS_70` | `aws_s3_bucket_policy.content` only | Accept (decision D-1): fires on plan JSON because Requirement 5 criterion 1 requires `Principal: "*"`; the grant names three keys, is conditioned on the Cloudflare IPv4 ranges, and an explicit Deny covers everything else. Confirmed on the CU-A4 plan JSON (RL-SCAN-CUA4-001) |
| `CKV_AWS_18`, `AWS-0089` | Legacy_Bucket | Already permitted (Requirement 13 criterion 7) |
| `CKV_AWS_21` (versioning) | any | Should not fire: all buckets are versioned. Remediate if it does |
| `CKV2_AWS_61` (lifecycle) | Legacy_Bucket | Accept: Requirement 2 criterion 6 forbids a noncurrent-expiry rule for 90 days, and the archive keeps history afterwards |

Recommendation: run both scanners in the CU-A3 Proposed_Run review (Operator workstation, same versions recorded) and against the CU-A4 plan JSON, and replace these predictions with the observed list in Run Log RL-SCAN.

Observed results (checkov 3.4.5, trivy 0.76.2, gitleaks 8.30.1):

| Configuration | checkov | trivy | Record |
| --- | --- | --- | --- |
| CU-A3, rebased and with both TLS denies | 91 passed, 2 failed: `CKV_AWS_54`, `CKV_AWS_56` on the Legacy PAB (interim) | Same 6 as the interim prototype row | RL-CUA3-001 |
| CU-A4 plan JSON (rebuilt, DV-9) | 1 passed (`CKV_AWS_93`), 1 failed: `CKV_AWS_70` on `aws_s3_bucket_policy.content`, permitted | No S3 check applies to a standalone policy resource; no evidence either way for the required-zero list | RL-SCAN-CUA4-001 |
| CU-A4 static `tf-files/` (interim) | 91 passed, 2 failed (`CKV_AWS_54`, `CKV_AWS_56`) | `AWS-0087`, `AWS-0093` (interim); `AWS-0089`, `AWS-0132`, `AWS-0320` on Legacy_Bucket; `AWS-0132` on Content_Bucket SSE | RL-SCAN-CUA4-001 |
| Final, `master` after CU-A5 | 82 passed, 0 failed | `AWS-0089`, `AWS-0132`, `AWS-0320` on Legacy_Bucket; `AWS-0132` on Content_Bucket SSE | RL-SCAN-001 |
| CU-A6 static `tf-files/` (follow-up, task 19.1) | 88 passed, 0 failed (5 new resources; the new checks `CKV_AWS_53` to `CKV_AWS_56`, `CKV_AWS_93`, and `CKV_AWS_300` pass) | As the final row, plus `AWS-0089` and `AWS-0320` on `aws_s3_bucket.legacy_state` (permitted by D-5) and `AWS-0132` on the Legacy_State_Bucket SSE (permitted) | RL-CUA6-001 |

`CKV_AWS_283` did not fire. In checkov 3.4.5 it is a data check on `aws_iam_policy_document`, which a plan JSON built from `planned_values` does not contain, so it was not evaluated on the plan JSON; it passed on every static policy document. Requirement 13 criterion 11 therefore adds nothing to the permitted set. `CKV_AWS_70` is not evaluated statically, because the policy is a data-source reference. The final checkov pass count (82) is lower than the prototype's 94 because the prototype counted 12 more passing checks in both states; no check is missing. The Scanner_Gate passed on the final configuration: the required-zero list is empty and every other finding is in the permitted set. CU-A6 keeps the required-zero list empty; its two new trivy check-and-resource pairs were outside the permitted set until D-5 admitted them under Requirement 13 criterion 9, so the gate still passes after CU-A6.

### Requirement traceability

| Requirement | Primary verification |
| --- | --- |
| 1 | Phase 0 `verify` at three points; NAT `post-phase0` |
| 2 | R2.2 safety read; first-delete probe; R2.3 record; NAT `post-phase0` |
| 3 | CU-A3 plan; PAB and logging read-backs; TLS probe of the virtual-hosted endpoint |
| 4 | Migration log: size, SHA-256, metadata read-back |
| 5 | Rendered-policy review; preconditions; NAT `post-repoint`; purge-and-retrieve; Range_Drift_Workflow |
| 6 | CU-C3 inventory; delivery verification; SSL pre-checks |
| 7 | Site verification commands; social re-scrape |
| 8 | Window checks; CU-A5 read-backs; NAT `post-lockdown` |
| 9 | Publish_Workflow steps 4-6 |
| 10 | 24-hour log check; monthly review; Synthetic_Check; analytics check (RL-ANALYTICS) |
| 11 | NAT and Owner_Access_Check |
| 12 | Recorded statements; RL-GEO after ruleset changes |
| 13 | validate; zero-change plans; Scanner_Gate |
| 14 | Preconditions; key review |
| 15 | RL-FREE; trust and permission review; zero-change migrations; branch protection tests; CloudTrail evidence; R15.19 completion check after CU-A6 |
| 16 | Phase and Change_Unit map gates; RL-HALT |

## Open items requiring a requirements amendment

Each item names the research result or design constraint, the criterion it conflicts with, and the proposed amendment. None blocks Phase 0. DOC-1 folded A-1 to A-10 and A-12 to A-14 into requirements.md. DOC-2 folded A-15 to A-22, which come from the Phase 1 and Phase 2 decisions DV-1 to DV-13, and closed A-11 without folding it because decision D-3 held. Criteria that DOC-2 added are appended at the end of their requirement, so existing criterion numbers are unchanged. DOC-3 folded A-23 to A-25, from decisions D-4, D-5, and DV-17, by amending existing criteria; it added no criterion.

| ID | Conflict | Criterion | Proposed amendment | Status |
| --- | --- | --- | --- | --- |
| A-1 | Spacelift's Terraform FOSS tool stops at 1.5.7, and `removed` blocks need 1.7. The design uses a `moved` block in CU-A1 that re-addresses the legacy policy and declares the interim policy, so CU-A2 imports no policy | R16.7 names "the `removed` block"; R16.5 lists the interim policy among CU-A2's imports | R16.7: "the `removed` block, or the equivalent declarative construct, in Requirement 13 criterion 12". R16.5: drop the interim policy from the import set when that construct already declares it. Alternative: switch to the OpenTofu vendor (O-2) | Folded into requirements.md by DOC-1. Task 4.2: Terraform FOSS 1.5.7 with the `moved` block (default kept) |
| A-2 | No Spacelift status for ignored pushes on Free, so the gate needs `.github/workflows/tf-gate.yml`, a file outside both permitted Change_Unit paths | R16.2, R16.6 steps 5 and 6 (DOC-1 inserted the tf-gate Change_Unit as step 5; the branch protection procedure, step 5 before DOC-1, is now step 6) | Add a Phase 1 Change_Unit CU-G1 that adds only `.github/workflows/tf-gate.yml`, gated by the R15.25 test pull requests | Folded into requirements.md by DOC-1. Task 4.3: CU-G1 accepted (default kept) |
| A-3 | Branch protection on the private `Terraform-CF-WAF` requires GitHub Pro or higher | R15.23 | If the account is on GitHub Free: upgrade to Pro, or make the repository public after review, or amend R15.23 to accept Spacelift run confirmation as the only gate for `Terraform-CF-WAF` | Folded into requirements.md by DOC-1. Task 4.1: the owner upgraded to GitHub Pro, so R15.23 stays as written |
| A-4 | `cloudflare_zone_settings_override` needs Zone Read; the DNS group is named "DNS Write" in the reference | R15.20 ("only" the listed groups) | Add "Zone Read"; name the DNS group "DNS Write (Edit in the UI)" | Folded into requirements.md by DOC-1 |
| A-5 | No Spacelift setting or policy governs fork runs on Free (the behavior is a default), and a user cannot fork their own repository into the same account | R15.13 | Accept as evidence a citation of the documented default together with a record that no push policy with `allow_fork` is attached; or a fork made from a second account or an organization the owner controls | Folded into requirements.md by DOC-1 |
| A-6 | Managed state is chosen only at stack creation, so creating AWS_Stack with the imported state, and hardening the state bucket, happen in P1-1 before CU-A1 | R16.6 step 1 lists only the Free-plan check and the role bootstrap | Add AWS_Stack creation with state import and R15.18 hardening to step 1 | Folded into requirements.md by DOC-1 |
| A-7 | The interim PAB values that R1.2 mandates produce `AWS-0087`, `AWS-0093`, `CKV_AWS_54`, `CKV_AWS_56` until CU-A5. R13.7 calls the permitted set closed while R13.9 allows recorded exclusions | R13.6, R13.7, R13.9 | State that the Scanner_Gate is evaluated on the CU-A5 configuration, and that R13.9 exclusions extend the R13.7 set. Add `AWS-0089` scoped to Log_Bucket if D-2 is accepted | Folded into requirements.md by DOC-1. D-1 and D-2 decided (task 4.4) |
| A-8 | Amplify serves repository files outside the Site file set (at least one file under `tf-files/` returned 200), so a `tf-files/`-only commit changes some served bytes | R15.4 | Scope R15.4 to the Site files, or add a separate change that restricts Amplify's published artifacts | Folded into requirements.md by DOC-1. Resolved by CU-R8 (DV-7): Amplify publishes only the Site files, so DOC-2 removed the scoping sentence from R15.4 (A-18) |
| A-9 | Run Log entries live in this file, and every file change after Phase 0 must be a Change_Unit | R16.1 | Allow documentation-only Change_Units under `.kiro/` outside the step sequence, batched as convenient | Folded into requirements.md by DOC-1 |
| A-10 | The dependency does not order changes that start in `Terraform-CF-WAF`; the step gates do | R15.2 ("so that … enforces the AWS-then-Cloudflare ordering") | Restate the purpose as a Cloudflare re-plan after each AWS apply; ordering stays with R16.9 | Folded into requirements.md by DOC-1 |
| A-11 | Conditional on D-3: only if an apply needs IAM reads. Deferred: DOC-1 does not fold it; it is folded in DOC-2 only if the first confirmed AWS_Stack apply fails on an IAM read | R15.9 ("no `iam:*`") | "no IAM write action", plus the four IAM read actions on the two role ARNs | Closed, not folded. The D-3 contingency did not trigger: the CU-A2 apply (task 7.13) and every later apply needed no IAM read, so R15.9 keeps "no `iam:*`" |
| A-12 | Spacelift reports through check runs as well as commit statuses, and by default posts PR comments and GitHub Deployments; the design disables comments and deployments with labels | R15.14 ("only commit status checks") | "status checks (commit statuses or check runs)" | Folded into requirements.md by DOC-1 |
| A-13 | Restoring the baseline ACL fails while `BlockPublicAcls` is `true`, so restoration deletes the PAB first | R1.7 | "restore the captured baseline Public_Access_Block absence, policy, and ACL, in that order" | Folded into requirements.md by DOC-1 |
| A-14 | Without anonymous list permission, S3 answers a version-specific GET for a nonexistent version with 403, not 404. The "HTTP 404 is a separate archive-integrity failure" branch of R11.5 and R11.13 can therefore never fire, and a purged or mistyped version ID passes as a refusal. The design moves archive-existence verification into the authenticated Owner_Access_Check (`head-object --version-id` for every recorded version, mode `archive`), which also runs at `post-phase0`, before Content_Bucket exists | R11.5, R11.13 (404 as archive-integrity failure in the unauthenticated test); R11.17 and R11.18 (Owner_Access_Check scope and timing: canary only, from the Content_Bucket policy Change_Unit on) | R11.5 and R11.13: report any status other than 403 as a failure, and verify that each recorded version still exists by an authenticated `head-object` naming that version ID in the Owner_Access_Check. Add an Owner_Access_Check criterion covering that archive check at every Negative_Access_Test run, including the post-Phase-0 run | Folded into requirements.md by DOC-1 |
| A-15 | Terraform Cloud was unavailable, so its workspace could not be locked and its state could not be pulled (DV-1) | R15.16 (import from the workspace; zero-change plan), R15.22 (lock the workspace), R16.6 step 4, R16.8 (zero changes) | R15.16 and R16.8: a plan that reports only permitted imports and zero adds, changes, and destroys passes. New R15.30: if the workspace state cannot be read, create Cloudflare_Stack with empty state and rebuild it by `import` blocks in the migration Change_Unit. R15.22: disabling the apply workflow replaces the lock when Terraform Cloud is unavailable; deleting the secret retires the Terraform Cloud token. R16.6 step 4: token and context, then the stack, then CU-C1 | Folded into requirements.md by DOC-2 |
| A-16 | Spacelift reports a zero-change Proposed_Run as conclusion `neutral` with title "Plan contains no changes", not `success` (DV-6) | R15.23, R15.25 ("reports success") | Count that exact `neutral` result from the Spacelift app as success | Folded into requirements.md by DOC-2 |
| A-17 | Both bucket policies deny requests without TLS, and the Content_Bucket policy is created deny-only by the provisioning Change_Unit, so the policy Change_Unit updates it and the policy holds a second Deny statement (DV-8) | R3.9, R5.13 ("the Deny statement"), R16.9 step 3 | R3.9: add the TLS deny to the Log_Bucket policy. New R5.20: the TLS deny on the Content_Bucket policy, created in step 1. R5.13: name the Deny statement in criterion 7. R16.9 step 3: the statements are added to the policy created in step 1 | Folded into requirements.md by DOC-2 |
| A-18 | CU-R8 adds a repository-root `amplify.yml`, a file that is neither under `tf-files/` nor a Site file, and after it no repository file outside the Site file set is served (DV-7) | R15.4 (scoping sentence), R7.7 (reason: build specification held in the console), R16.2 | R15.4: drop the scoping sentence. R7.7: the build specification is `amplify.yml`. R16.2: an exception for the Change_Unit that changes only `amplify.yml` | Folded into requirements.md by DOC-2 |
| A-19 | Phase 1 and Phase 2 needed Change_Units that the planned sequence did not list: CU-G2 and CU-G3 (tf-gate corrections), CU-R8 (Amplify allowlist), CU-C2a (origin certificate) | R16.1, R16.2 (tf-gate Change_Unit adds only `tf-gate.yml`), R16.6, R16.9 (fixed step lists) | New R16.16: a corrective Change_Unit is allowed when a gate, pre-check, or review finding needs it, with owner approval, recorded in the design map, and gated on its own. R16.2: a tf-gate correction changes only `tf-gate.yml` | Folded into requirements.md by DOC-2 |
| A-20 | The owner has no Facebook account, so the Facebook Sharing Debugger cannot be used (DV-13) | R7.9, R8.2 | Where the owner has no Facebook account, fetch the page and its `og:image` with Facebook's crawler user agent, following redirects, and accept that the cached preview is not refreshed | Folded into requirements.md by DOC-2 |
| A-21 | Spacelift has no plan-JSON export, and the CU-A4 plan JSON was rebuilt from the run's planned changes (DV-9) | R13.13 ("plan JSON of the … Proposed_Run") | Accept a plan JSON rebuilt from the Spacelift run's planned resource changes that carries the exact planned policy document | Folded into requirements.md by DOC-2 |
| A-22 | The origin certificate is a DNS-validated customer ACM certificate whose renewal depends on a Cloudflare DNS record (DV-11) | none (new constraint) | New R6.17: declare the validation CNAME DNS only in Terraform_Cloudflare and keep it while the certificate is in use | Folded into requirements.md by DOC-2 |
| A-23 | CU-A6 brings Legacy_State_Bucket under Terraform_AWS, so both integration roles need its bucket ARN (D-4) | R15.8, R15.9 (three bucket ARNs); Apply_Role glossary entry | Add Legacy_State_Bucket to both bucket lists and to the glossary entry; bucket ARN only, no delete action, no object action | Folded into requirements.md by DOC-3 |
| A-24 | trivy reports `AWS-0089` and `AWS-0320` on `aws_s3_bucket.legacy_state`, outside the R13.7 scopes (D-5) | R13.7 | Extend the `AWS-0089` and `AWS-0320` scopes to `aws_s3_bucket.legacy_state` | Folded into requirements.md by DOC-3 |
| A-25 | R15.19 is implemented by S3 Lifecycle, and `NoncurrentVersionExpiration` has no date option, so noncurrent versions that Operator Records do not hold expire before the 30-day trigger (DV-17) | R15.19 | Allow a Lifecycle implementation that holds the current version to the end of the retention, allow earlier expiry of unrecorded noncurrent versions only as a recorded owner-accepted deviation, define completion as zero versions and zero delete markers, and keep the bucket | Folded into requirements.md by DOC-3 |

Not a conflict, recorded for completeness: Cloud Connector arrived in provider 4.41.0 and the latest v4 is 4.52.10, both consistent with the R6.2 constraint `>= 4.52, < 5.0`; the S3 restriction that keeps `ExpiredObjectDeleteMarker` out of an Expiration element that has `Days` is handled with two rules and still meets R3.10.

## Appendix A: Run Log

### Rules

- This file is in a public repository. A Run Log entry never contains credentials, API tokens, Spacelift External IDs or integration IDs, presigned URLs, the Operator's source IP address, object version IDs, or raw test output. Those stay in Operator Records; the Run Log holds a summary and, where useful, the SHA-256 of the private record.
- The same applies to the other identifiers DOC-1 to DOC-3 keep out of this file: the AWS account ID and canonical user ID (O-13), Spacelift's AWS principal account, the Cloudflare zone ID and ruleset ID (`<ZONE_ID>`, `<RULESET_ID>`), ACM certificate ARNs and validation record values, Amplify app IDs and the CloudFront origin hostname, the owner's IAM user name (`<ADMIN_IAM_USER>`), AWS CLI and spacectl profile names, the owner's email address and signing-key fingerprint, the real key of the unpublished resume variant (`unpublished-variant-a.pdf`), every IP address other than Cloudflare's published ranges, cf-ray values, and S3 request IDs. Spacelift run IDs, GitHub pull request, workflow run, and check run numbers, and commit SHAs grant no access and may appear.
- Timestamps are UTC, ISO 8601.
- Each entry is added through a documentation Change_Unit (open item A-9).
- Entry IDs: `<TYPE>-<NNN>`. Entry types without a template (Change_Unit records such as RL-CUA3, and Operator procedures such as RL-HOOKS) use the same `Field: value` form. A draft whose facts were later corrected is published with the corrected facts and says so.

### Templates

**RL-RESTORE: restoration record (Requirement 1 criterion 7)**

```text
ID:
Mutation step in effect: PAB | policy | ACL
Object key:
Observed: status= content-type= body-length=
Observed at (UTC):
Restoration performed at (UTC):
Post-restoration verification: 3/3 pass | details
Private record SHA-256:
```

**RL-HALT: halt record (Requirement 16 criterion 15)**

```text
ID:
Halted step: (P0 | P1-1 | CU-A1 | … | CU-A5)
Failed gate and criterion:
Halt began (UTC date):
Rollback performed (criterion that governed it):
Reviews: <date> resume | roll back further | stay halted, reason
Open Spacelift runs at review:
```

**RL-ACCEPT: compatibility-loss acceptance (Requirement 8 criterion 6)**

```text
ID:
Statement: as recorded under "Recorded decisions and statements"
Accepted by: owner
Accepted at (UTC), before CU-A5 merged:
```

**RL-NAT: Negative_Access_Test run (Requirement 11 criterion 9)**

```text
ID:
Run label: post-phase0 | post-repoint | post-lockdown
Started (UTC):
nat.py SHA-256:
Assertions / failed:
Report SHA-256 (private):
Exit status:
Owner_Access_Check: pass | fail (archive mode at post-phase0, open item A-14; full mode from CU-A4 on)
```

**RL-SSL: SSL pre-check (Requirement 6 criteria 14 and 15)**

```text
ID:
Dashboard mode before CU-C2:
ssl_automatic_mode before CU-C2:
www.crgomez.com origin certificate: verify=0 notAfter= SAN covers name: yes|no
crgomez.com (apex, proxied to CloudFront) origin certificate: verify=0 notAfter= SAN covers name: yes|no
After apply: www status= apex status=
```

**RL-DELIVERY: delivery verification (Requirement 5 criterion 14, Requirement 6 criterion 6)**

```text
ID:
Trigger: first configuration | change to Cloud_Connector_Rule | Cache_Rule | field record | SSL mode
URL:
Purged at (UTC):
Status / length / stored size:
cf-ray present: yes|no   x-amz-request-id: absent|present   x-amz-id-2: absent|present
Zone SSL mode:
```

**RL-RULES: pre-takeover rule inventory (Requirement 6 criteria 12 and 13)**

```text
ID:
http_request_cache_settings rules found:
http_response_headers_transform rules found:
Cloud Connector rules found:
Action for each found rule: declared in CU-C3 | recorded for removal
Zone Caching Level (dashboard / API value): Standard / aggressive | other (CU-C3 blocked)
```

**RL-GEO: geo-block state after a ruleset apply (Requirement 12 criterion 8)**

```text
ID:
Apply run:
Deployed action: block
Deployed countries: CN IR RU BY KP AF VE JM
Published_Document skip rule: absent
Matches the recorded statements: yes | no (design updated in Change_Unit …)
```

**RL-FREE: Spacelift Free-plan verification (Requirement 15 criteria 27 and 28)**

```text
ID:
Checked at (UTC):
AWS integration, separate read/write attachments: available | unavailable
Stack dependencies:
Spacelift-managed state:
Contexts with secret variables:
Autodeploy disabled:
No Proposed_Runs for fork PRs (default; no allow_fork policy):
Decision: proceed | stop (capability …)
```

**RL-FORK: fork evidence (Requirement 15 criterion 13)**

```text
ID:
Stack:
Evidence form: observed fork PR with no Proposed_Run | documented default + no push policy attached
Detail:
```

**RL-BP: branch protection (Requirement 15 criteria 23-25)**

```text
ID:
master rules read back: PR required, check tf-gate required, no bypass
main rules read back: PR required, check <Spacelift check name> required, no bypass
Enforcement mechanism for Site-only PRs: tf-gate workflow
Spacelift AWS_Stack check name:
Site-only test PR: mergeable without AWS_Stack status: yes|no
tf-files test PR: unmergeable until Proposed_Run success: yes|no
Check-run summary content (no plan body): yes|no
Both test PRs closed unmerged at (UTC):
```

**RL-TOKEN: Cloudflare token groups (Requirement 15 criterion 20)**

```text
ID:
Zone scope: <ZONE_ID> only
Groups as shown in the UI:
Account-level permissions: none
```

**RL-SCAN: Scanner_Gate result (Requirement 13 criteria 6-11)**

```text
ID:
Change_Unit / configuration state:
checkov version / trivy version:
Findings: <check id> <resource> required-zero|permitted|new
CKV_AWS_283 on planned Content_Bucket policy: fired | not fired
New exclusions recorded with reasons:
Gate: pass | fail
```

**RL-CLOUDTRAIL: apply identity (Requirement 15 criterion 29)**

```text
ID:
Spacelift run ID:
Window (UTC):
S3 bucket-configuration writes by Apply_Role session: <count>
S3 bucket-configuration writes by <ADMIN_IAM_USER>: 0
Private output SHA-256:
```

**RL-ANALYTICS: per-path analytics on the current plan (Requirement 10 criteria 7 and 8)**

```text
ID:
Checked at (UTC):
Per-path request counts for field.crgomez.com available: yes | no
If no: per-document download counts are unavailable on the current plan, and S3 server
access logs cannot substitute because they count only Edge cache misses.
```

### Entries

**Phase 0: completed, gate passed (Requirement 16 criterion 4)**

```text
Completed at (UTC): 2026-11-23T07:00:09Z (the archive Owner_Access_Check, the last gate item, finished)
R1.6 verification: passed at all three verification points (after PAB, after policy, after ACL)
R2.3 record: exists for all five deleted Unreferenced_Objects
First Negative_Access_Test (post-phase0): exit 0, RL-NAT-001
Owner_Access_Check archive: pass, exit 0
Gate: pass
```

**RL-NAT-001**

```text
ID: RL-NAT-001
Run label: post-phase0
Started (UTC): 2026-11-23T06:59:50Z
nat.py SHA-256: 2c4c165649be68b0e840a8ea1ce5d2ce1bc76111bd824bdbfe4be3e91400f458
Assertions / failed: 19 / 0
Report SHA-256 (private): a47d78cfb48f54d120bd0c8f29ca0bc86127fa82597489063d1c639a5463e8b6
Exit status: 0
Owner_Access_Check: pass (archive mode, 6/6 recorded noncurrent versions exist, exit 0, completed by 2026-11-23T07:00:09Z)
Per-assertion summary (pass / fail):
  R11.2  Legacy_Bucket ListBucket refused (403): 1 / 0
  R11.3  Legacy_Bucket ListBucketVersions refused (403): 1 / 0
  R11.4  Legacy_Bucket GetObject of the Unreferenced_Object keys refused (403): 6 / 0
  R11.5  input check, exactly 5 deleted-object versions recorded: 1 / 0
  R11.13 input check, at least 1 pre-existing noncurrent version recorded: 1 / 0
  R11.5  noncurrent-version GET of the deleted objects refused (403): 5 / 0
  R11.13 pre-existing noncurrent-version GET refused (403): 1 / 0
  R1.6   interim GetObject of the Retained_Objects (200, type, length): 3 / 0
  Content_Bucket assertions: not run (R11.9; Content_Bucket does not exist at post-phase0)
```

**Phase 1: completed, gate passed (Requirement 16 criterion 6)**

```text
Checked at (UTC): 2026-11-30T06:14Z to 06:25Z (task 8, read-only checkpoint); verdict: complete
Step 1 (P1-1): RL-FREE-001 proceed; Legacy_State_Bucket hardened (PAB 4 x true, AES256); state snapshot taken;
  AWS_Stack created with the imported S3 state; integration roles bootstrapped by CLI; integrations attached read / write
CU-A1 (PR #12): Proposed_Run 0 to add / 0 to change / 0 to destroy, one move. Tracked run 01M8HSR9KBYZDTS5MMJDBRQHFK
  stopped in Unconfirmed, confirmed 2026-11-28T19:32:06Z, move applied; no force apply (R-7 resolved).
  Gate verified 2026-11-28T19:45:00Z (starts the R15.19 30-day clock)
CU-A2 (PR #13): Proposed_Run 6 to import, 0 / 0 / 0. Tracked run 01M8HY07KQB1BSQRQY54P6Z335 confirmed 2026-11-28T20:38:40Z,
  "6 imported, 0 added, 0 changed, 0 destroyed". Fresh tracked run 01M8HZ5EZ0GGBAKZZK8Q20Q8YD: no changes.
  D-3 held (no IAM read at apply); A-11 not folded. The reverted sensitive() wrap kept the plan zero-change (CU-A2 note)
CU-C1 (Terraform-CF-WAF PR #5): 1 to import, 0 / 0 / 0, state rebuilt by import (DV-1); RL-CUC1-001 to RL-CUC1-003
Terraform Cloud apply path: retired (RL-TFC-RETIRE-001, RL-TFC-RETIRE-002)
CU-G1 (PR #14), CU-G2 (PR #15), CU-G3 (PR #18): tf-gate workflow (RL-CUG1-001 to RL-CUG3-001)
Branch protection: both branches read back as configured; R15.25 test pull requests gave the expected results after CU-G3 (RL-BP-001)
Fork evidence: RL-FORK-AWS-001, RL-FORK-CF-001
Gate: pass
```

**RL-FREE-001**

```text
ID: RL-FREE-001
Checked at (UTC): 2026-11-28T17:27:16Z (owner, Spacelift UI; US-hosted tenant, Free plan)
AWS integration, separate read/write attachments: available
Stack dependencies: available
Spacelift-managed state: available
Contexts with secret variables: available
Autodeploy disabled: available
No Proposed_Runs for fork PRs (default; no allow_fork policy): available
Decision: proceed (R15.28 not triggered)
```

**RL-TOKEN-001**

```text
ID: RL-TOKEN-001
Recorded at (UTC): 2026-11-28T22:34:12Z (attachment confirmed 22:56:31Z)
Zone scope: <ZONE_ID> only (crgomez.com, "Specific zone")
Groups as shown in the UI: DNS Edit, Zone Settings Edit, Zone WAF Edit, Cache Rules Edit, Transform Rules Edit,
  Cloud Connector Edit, Zone Read (all zone level)
Account-level permissions: none
Other: no expiry set (owner choice); no client IP filter; stored only as write-only CLOUDFLARE_API_TOKEN in context
  cloudflare-zone-token, attached only to Cloudflare_Stack. DNS Edit proven by the CU-C2a apply, Zone Settings Edit by CU-C2
```

**RL-STACK-001: Cloudflare_Stack creation (task 7.17)**

```text
ID: RL-STACK-001
Created at (UTC): 2026-11-28T22:55:09Z; read back 22:56:31Z, 28 / 28 checks pass
Stack: crgomez-cloudflare; crgomez/Terraform-CF-WAF, main, repository root; Terraform FOSS 1.5.7
State: Spacelift-managed, empty (no state upload; DV-1)
Autodeploy / autoretry / administrative / local preview: off / off / off / off; deletion protection on
Labels: feature:ignore_runtime_config, feature:disable_pr_comments, feature:disable_pr_delta_comments, ghenv:-
Context: cloudflare-zone-token, attached to this stack only; no cloud integration
Dependency: on crgomez-aws, 0 references, triggerAlways false
VCS checks: INDIVIDUAL; "Create check on failures only" and "Skip unchanged stacks" off
Incident: the first create failed to resolve the private repository; the owner added it to the Spacelift GitHub App
  installation and the retry succeeded. Nothing was created by the failed attempt
Rollback: turn deletion protection off, then delete the stack; context and token unaffected
```

**RL-CUC1-001: CU-C1 pull request and Proposed_Run (task 7.18)**

```text
ID: RL-CUC1-001
PR opened at (UTC): 2026-11-28T23:01:46Z; crgomez/Terraform-CF-WAF#5, cu-c1-spacelift-migration -> main
Diff: cloudflare.tf (cloud block removed, provider >= 4.52, < 5.0, required_version >= 1.5.7, locals); lock file
  (cloudflare 4.52.10); imports.tf (one import block, task 7.29); .github/workflows/terraform.yml deleted
Ruleset ID source: the suffix of the cf-terraforming resource name in cloudflare_ruleset.tf (DV-2)
Local checks (Terraform 1.5.7): fmt, init -backend=false, validate pass; lock file unchanged; gitleaks: no leaks
Proposed_Run: 01M8J699CSDB3TMABTVE5VBK24, 1 to import, 0 to add, 0 to change, 0 to destroy; no ruleset attribute diff
GitHub check: spacelift/crgomez-cloudflare (check run, success)
Gate (R15.30): met
```

**RL-CUC1-002: CU-C1 commits re-signed (task 7.19)**

```text
ID: RL-CUC1-002
Re-signed and force-pushed at (UTC): 2026-11-29T16:45:48Z; owner-approved, branch cu-c1-spacelift-migration only
Reason: main requires signed commits and both commits were unsigned
Method: rebase with --exec "commit --amend --no-edit -S" (SSH signing key, settings passed per command, no git config
  written); content unchanged (git diff of old and new heads empty); GitHub verification: verified, both commits
Push: --force-with-lease on the expected old head
Proposed_Run: 01M8M35MGAFAH7TV1ATSB1EQNT, 1 to import / 0 / 0 / 0; gate met; Greptile Review and Security success
```

**RL-CUC1-003: CU-C1 merged and confirmed (task 7.19)**

```text
ID: RL-CUC1-003
Merged at (UTC): 2026-11-29T16:58:44Z by the owner; merge commit b3528c7c (verified)
GitHub Actions: 0 runs for the merge commit; terraform.yml absent on main; workflow no longer listed
Tracked run: 01M8M3XCBCM1S61CDWGX5YWNTT, 1 to import / 0 / 0 / 0; Unconfirmed 16:59:09Z; confirmed 16:59:18Z by the owner;
  "Apply complete! Resources: 1 imported, 0 added, 0 changed, 0 destroyed."
Tracked-run check name: spacelift/crgomez-cloudflare/tracked (not required)
State: the geo-block ruleset only
Fresh tracked run: 01M8M45WT2PD9PWG5YVYM52RCN (spacectl stack deploy --sha), no changes, never Unconfirmed
Gate (R15.16, R15.30, R16.8): pass
```

**RL-TFC-RETIRE-001 and RL-TFC-RETIRE-002: Terraform Cloud apply path retired (task 7.20)**

```text
ID: RL-TFC-RETIRE-001
Action: gh secret delete TF_API_TOKEN on crgomez/Terraform-CF-WAF at 2026-11-29T22:21:15Z (owner-approved);
  read back: 0 Actions secrets; no Dependabot, Codespaces, or environment secret
Workspace lock: not applicable (DV-1; workflow disabled 2026-11-28, deleted by CU-C1)
State copy: none (state rebuilt by import); no local Terraform Cloud credentials
ID: RL-TFC-RETIRE-002
Action: deleted pre-feature branch stg, the last branch that still carried terraform.yml, at 2026-11-29T22:48:12Z
  (owner-approved; its head is reachable from main, so restore is one push)
Read-back: terraform.yml and TF_API_TOKEN referenced on no remote branch
Old Cloudflare token revoked at Cloudflare: confirmed by the owner 2026-11-29T22:48:40Z
Terraform Cloud token behind the deleted secret: cannot be revoked without Terraform Cloud; nothing uses it
```

**RL-CUG1-001: CU-G1 pull request (task 7.21)**

```text
ID: RL-CUG1-001
PR opened at (UTC): 2026-11-29T22:31:28Z; crgomez/AmplifyAppResume#14, cu-g1-tf-gate -> master
Before: master not protected, no ruleset, no repository variable
Rebase: signed rebase onto master; diff = .github/workflows/tf-gate.yml only, byte-identical to the design block
Lint: zizmor default persona no findings; auditor persona 3 low/info items, not changed; gitleaks: no leaks
tf-gate run 46318258795: success, "No file under tf-files/; no AWS_Stack status required."
Greptile Review: 2 P1 comments (3,000-file cap; edited missing from the trigger), fixed in RL-CUG1-002 (DV-3)
Greptile Security: paused (organization out of review credits)
Spacelift: no run or check run for the branch (no file under tf-files/)
```

**RL-CUG1-002: CU-G1 pre-merge fix (task 7.22)**

```text
ID: RL-CUG1-002
Commit: 60ca3caa (signed, verified), .github/workflows/tf-gate.yml only, +15 -2; fast-forward push, no force
Change: trigger adds edited; changed_files read at run time, fail when not a number, >= 3000, or not equal to the
  number of entries; names and count read from one listing
Stub-gh matrix: 12 / 12 pass; the same matrix on the previous head passed 4 cases that should fail
Live: tf-gate run 46320310839 (synchronize) and 46320422106 (edited, Greptile description edit) success
Greptile: confidence 5/5; both threads answered with the commit and resolved
```

**RL-CUG1-003: CU-G1 merged (task 7.22)**

```text
ID: RL-CUG1-003
Merged at (UTC): 2026-11-29T23:06:58Z by the owner; merge commit a10b4327 (verified); only tf-gate.yml added
Spacelift: commit ignored ("no files in the project root were affected"); no tracked or proposed run; 0 check runs
Gate (R15.3, R15.24): pass
```

**RL-VAR-001: repository variable SPACELIFT_AWS_CHECK_NAME (task 7.23)**

```text
ID: RL-VAR-001
Created at (UTC): 2026-11-29T23:16:18Z (owner-approved)
Value: spacelift/crgomez-aws (21 bytes), from the CU-A1 check run; cross-checked on the CU-A2 head: check run name
  spacelift/crgomez-aws from app us-spacelift-io (ID 1021393), conclusion success
Read-back: exact value, no trailing whitespace; the only repository variable
Note: the CU-G1 gate matched by name only, so any app could post that name; closed by CU-G2 (RL-CUG2-001)
```

**RL-BP-CF-001 and RL-BP-CF-002: branch protection on main in crgomez/Terraform-CF-WAF (task 7.25)**

```text
ID: RL-BP-CF-001
Changed at (UTC): 2026-11-28T23:07:21Z to 23:08:06Z (owner-approved)
Change: required approvals 1 -> 0 (the sole owner cannot approve his own PR); required check spacelift/crgomez-cloudflare
  pinned to app ID 1021393; strict already on
ID: RL-BP-CF-002
Changed at (UTC): 2026-11-29T22:20:43Z to 22:21:08Z (owner-approved)
Change: "Do not allow bypassing the above settings" (enforce_admins) false -> true; nothing else
Result: PR required, spacelift/crgomez-cloudflare required, no bypass, signed commits, resolved conversations,
  up-to-date branch, no force push, no deletion; no ruleset
Note: tracked runs post spacelift/crgomez-cloudflare/tracked, which is not required
```

**RL-BP-MASTER-001: branch protection on master in crgomez/AmplifyAppResume (task 7.24)**

```text
ID: RL-BP-MASTER-001
Changed at (UTC): 2026-11-29T23:21:43Z to 23:21:45Z (owner-approved)
Before: not protected; no ruleset; no effective rule
Change: PR required (0 approvals); required check tf-gate from app ID 15368 (GitHub Actions); strict; enforce_admins on;
  conversation resolution; signed commits; no force push; no deletion
Read-back: 20 / 20 checklist items pass; same as main in Terraform-CF-WAF apart from the required check
Finding: legacy Amplify repository webhooks answered HTTP 400; builds were later shown to arrive through the Amplify
  GitHub App (DV-15, RL-HOOKS-001)
```

**RL-CUG2-001: CU-G2 merged and audited (task 7.26 prerequisite)**

```text
ID: RL-CUG2-001
Merged at (UTC): 2026-11-29T23:46:50Z by the owner; PR #15, merge commit e0da3021 (verified); tf-gate.yml only, +7 -13
Change (DV-4): check runs filtered by name and app ID 1021393; commit-status fallback and statuses: read removed
Stub-gh matrix: the 12 CU-G1 cases unchanged; 4 new cases (other-app name match, spoof newer than a real failure,
  status-only success, real Spacelift success) behave as intended; the old gate passed the 3 bypass cases
Live: tf-gate runs 46324687521 and 46324840156 success; Spacelift ignored the merge commit
Owner action reported: Greptile granted "Administration: read" on its app installation before the merge
Residual risk found: the required tf-gate check trusts any GitHub Actions run of that name (risk R-13)
```

**RL-ACTIONS-001: GitHub Actions settings (task 7.26 prerequisite)**

```text
ID: RL-ACTIONS-001
Changed at (UTC): 2026-11-30T00:26:54Z to 00:26:55Z (owner-approved changes A and B only)
A: fork pull request workflow approval first_time_contributors -> all_external_contributors
B: default GITHUB_TOKEN permissions write -> read; Actions may approve pull requests true -> false
Check before B: no workflow relied on the default write token (tf-gate declares read-only permissions; CodeQL default
  setup sets its own)
Collaborators: the owner only; no pending invitation
Owner rule recorded: do not approve a fork workflow run for a pull request that changes anything under .github/ (R-13)
```

**RL-BP-TEST-001: branch-protection test pull requests opened (task 7.26)**

```text
ID: RL-BP-TEST-001
Opened at (UTC): 2026-11-30T04:57:51Z (#16, bp-test-site) and 04:57:54Z (#17, bp-test-tf), owner-approved
Precondition: VCS check options both off (read 04:51:52Z)
#16 (comment in minimalist-sample.html): tf-gate success "No file under tf-files/"; no Spacelift check; mergeable. As designed
#17 (comment in tf-files/var.tf): Proposed_Run 01M8ND23V44Y5J8N0WAG5G1XZ0, delta 0 / 0 / 0; Spacelift check run conclusion
  neutral, title "Plan contains no changes"; tf-gate failed it ("concluded neutral"). Not as designed: fixed by CU-G3
Check-run text (R-4): "### [crgomez-aws](<run link>)" and "#### No Changes"; no plan body; no Spacelift comment or review
Local note: an iCloud-evicted object store gave "mmap failed"; reading the evicted files restored them (no content change)
```

**RL-CUG3-001: CU-G3 built and merged (task 7.26 prerequisite)**

```text
ID: RL-CUG3-001
Commit: 10ddd068 (signed), tf-gate.yml only, +7 -3; the agent's push was refused by its action policy, so the owner
  pushed and opened PR #18 and merged it at 2026-11-30T05:37:47Z (merge commit fa80f2d0, verified)
Change (DV-6): pass on neutral only with the exact title "Plan contains no changes" from app ID 1021393
Stub-gh matrix: 22 / 22 as intended; the CU-G2 gate missed the two no-change cases
Live: tf-gate success twice on the PR head; Spacelift ignored the merge commit; Amplify build succeeded
```

**RL-BP-TEST-002: tf-files test pull request re-tested after CU-G3 (task 7.26)**

```text
ID: RL-BP-TEST-002
Action: GitHub "Update branch" on #17 at 2026-11-30T05:40:49Z (owner-approved); new head 6b4c8a5c
Result: blocked on every poll while Proposed_Run 01M8NFH2Q49F2VK77GDMHBTEG8 planned (delta 0 / 0 / 0); check run
  neutral "Plan contains no changes"; tf-gate runs 46361217011 and 46361339214 success ("zero-change plan");
  mergeable at 05:42:46Z. As designed
#16: behind master after CU-G3 (strict mode); not updated
```

**RL-BP-001**

```text
ID: RL-BP-001
master rules read back: PR required, check tf-gate required, no bypass: yes (app ID 15368; strict; signed commits;
  conversation resolution; no force push or deletion; no ruleset)
main rules read back: PR required, check spacelift/crgomez-cloudflare required, no bypass: yes (app ID 1021393; same extras)
Enforcement mechanism for Site-only PRs: tf-gate workflow (master fa80f2d0, after CU-G3)
Spacelift AWS_Stack check name: spacelift/crgomez-aws
Site-only test PR: mergeable without AWS_Stack status: yes (#16)
tf-files test PR: unmergeable until Proposed_Run success: yes, after CU-G3 (#17; RL-BP-TEST-001, RL-BP-TEST-002)
Check-run summary content (no plan body): yes (zero-change plan observed here; plans with changes observed later, R-4)
Both test PRs closed unmerged at (UTC): #16 2026-11-30T06:10:12Z, #17 06:10:15Z; both branches deleted 06:10:16Z / 06:10:17Z
No Spacelift run was triggered, confirmed, or discarded by the closes or deletions
```

**RL-FORK-AWS-001**

```text
ID: RL-FORK-AWS-001
Stack: crgomez-aws (crgomez/AmplifyAppResume, public)
Evidence form: documented default + no push policy attached
Detail: Spacelift runs nothing for a fork pull request unless a push policy allow_fork rule permits it
  (https://docs.spacelift.io/concepts/policy/push-policy, "Allow forks"). Read 2026-11-30T06:06:36Z: 0 policies attached
  to the stack and 0 policies in the account, so none can auto-attach by label; the GraphQL schema has no fork setting.
  Supporting: 0 forks exist; the owner is the only collaborator; fork workflow runs need owner approval (RL-ACTIONS-001)
```

**RL-FORK-CF-001**

```text
ID: RL-FORK-CF-001
Stack: crgomez-cloudflare (crgomez/Terraform-CF-WAF, private)
Evidence form: documented default + no push policy attached
Detail: same documented default and the same reads as RL-FORK-AWS-001 (2026-11-30T06:06:38Z): 0 policies attached or in
  the account. Second barrier: a private repository owned by a personal account can be forked only by people with access,
  and the owner is the only collaborator
```

**Phase 2: completed, gate passed (Requirement 16 criterion 9)**

```text
Checked at (UTC): 2026-12-16T06:05Z to 06:15Z (task 16, read-only checkpoint); verdict: complete
Pre-work: fresh no-change tracked runs on both stacks (RL-DRIFT-001); CU-R8 closed R-8 (RL-CUR8-001)
Step 1 CU-A3 (PR #20): 15 added; read-backs and TLS gate pass; log delivery confirmed (RL-CUA3-001, RL-CUA3-002)
Step 2 content migration: three objects and the Canary_Object, 38 / 38 checks (RL-MIGRATE-001, RL-MIGRATE-002)
Step 3 CU-A4 (PR #21): 1 changed; rendered policy, read-back, scanner, and Owner_Access_Check pass
  (RL-CUA4-001 to RL-CUA4-003, RL-SCAN-CUA4-001, RL-OAC-CUA4-001)
Step 4 CU-C2 (Terraform-CF-WAF PR #7), after CU-C2a (PR #6) and the origin certificate switch: www 200, no 526 (RL-SSL-001)
Step 5 CU-C3 (Terraform-CF-WAF PR #8): purge-and-retrieve and cf-ray checks pass (RL-DELIVERY-001)
Step 6 CU-S1 (PR #22): Site verification pass; NAT post-repoint exit 0 (RL-CUS1-001, RL-NAT-002)
Step 7 CU-A5 (PR #23): merged inside the window after RL-ACCEPT-001; read-back pass; NAT post-lockdown exit 0
  (RL-CUA5-001, RL-LOCKDOWN-001, RL-NAT-003)
Halts: one, at the CU-C2 pre-check (2026-12-06T23:42Z to 2026-12-07T07:39Z, under one day), recorded in RL-SSL-001
Gate: pass
```

**RL-DRIFT-001: Phase 2 pre-work drift check**

```text
ID: RL-DRIFT-001
Triggered at (UTC): 2026-12-02T00:55:33Z (crgomez-aws) and 00:58:35Z (crgomez-cloudflare), owner-approved
crgomez-aws: tracked run 01M8T3ZW9XW9JNTVX1F9747Z9B on fa80f2d0, all deltas 0, "No changes", never Unconfirmed
crgomez-cloudflare: tracked run 01M8T45DDY1XHVYN04D57BFWK3 on b3528c7c, all deltas 0, "No changes"
Dependency: the AWS run also queued Cloudflare run 01M8T3ZWBPZXRWFMBPQKK4PH0V (no changes) although the dependency has
  0 references and triggerAlways false (run flow item 6)
```

**RL-BRANCH-CLEANUP-001: merged branches and worktrees (task 9.1 pre-work)**

```text
ID: RL-BRANCH-CLEANUP-001
Run at (UTC): 2026-12-02T01:01:58Z to 01:02:39Z, owner-approved
Remote: 7 merged branches deleted (cu-a1, cu-a2, cu-g1, cu-g2, cu-g3, doc-1-amendments; cu-c1 in Terraform-CF-WAF); each
  guarded (not protected, behind the default branch, its PR merged, no open PR) and read back 404
Local: the matching worktrees and branches removed (clean; only provider caches); one pre-rebase backup kept for the owner
Spacelift: no run created; Amplify: unaffected (no branch auto-creation or auto-deletion)
```

**RL-HOOKS-001: webhooks for deleted Amplify apps removed (CU-R8 pre-work)**

```text
ID: RL-HOOKS-001
Run at (UTC): 2026-12-02T01:23:33Z to 01:24:19Z, owner-approved
Removed: 3 repository webhooks whose Amplify app was not found in any of the 17 enabled regions; each read back 404
Kept: the webhook for the current app (it also answers HTTP 400; builds do not depend on it)
Travis CI: a GitHub App installation, not a webhook; removal is an owner UI step (reported queued by the owner)
Result: the CU-R8 merge built as Amplify job 69, so builds arrive through the Amplify GitHub App (DV-15)
```

**RL-CUR8-001: CU-R8 Amplify publishes only Site files**

```text
ID: RL-CUR8-001
PR: #19, created 2026-12-02T01:21:41Z; commit 17c09788 (signed, verified), amplify.yml only, +24
amplify.yml: the console buildSpec with only the frontend build commands and baseDirectory changed; backend phase,
  version, and cache identical
Dry run on git archive of master: dist/ holds exactly the 8 Site files, byte-identical to git; missing files fail the build
Checks: tf-gate success x2 ("No file under tf-files/"); Greptile Review 0 comments; Greptile Security safe to merge;
  no Spacelift run; no Amplify preview (public repository, app with a service role)
Merged at (UTC): 2026-12-02T01:45:42Z by the owner (merge a1ef17e3)
Post-merge probe (owner-run, finished 01:48:39Z): Amplify job 69 SUCCEED using amplify.yml; on both domains the 8 Site files
  return 200 and equal git, and /README.md, /amplify/team-provider-info.json, /amplify.yml, and six /tf-files/* return 404
R-8: closed
```

**RL-CUA3-001: CU-A3 pull request, pre-merge fixes, merge (tasks 9.1 and 9.2)**

```text
ID: RL-CUA3-001
Rebase: signed rebase onto a1ef17e3 dropped two stale pre-rebase CU-A1/CU-A2 commits; diff only under tf-files/
Scans (checkov 3.4.5, trivy 0.76.2, gitleaks 8.30.1): no new finding (Scanner_Gate table)
PR #20 opened 2026-12-02T02:35Z; Proposed_Run 01M8T9AASQD5CFRY7B262XMHN6: 14 to add, 0 / 0
Greptile Security P2 1, owner "option 1": DenyInsecureTransport on the Log_Bucket policy (commit 8a415693, owner push);
  Proposed_Run 01M8TB778G9AJDHTCGVF2ZFFE6: 14 to add, 0 / 0
Greptile Security P2 2, owner "option 2": deny-only Content_Bucket policy in CU-A3 (commit c5d7586d, owner push);
  Proposed_Run 01M8TCVFJ2P6908EPFCY08T03M: 15 to add, 0 / 0; checks success; all review threads resolved
Merged at (UTC): 2026-12-02T03:44:27Z by the owner (merge c30707b5)
Tracked run: 01M8TDN5YX1MYHQCN11H1T4AXM confirmed 03:46:49Z by the owner, "15 added, 0 changed, 0 destroyed";
  dependent Cloudflare run: no changes
Check-run summary: counts and resource addresses only, no plan body
```

**RL-CUA3-002: CU-A3 gate (task 9.3)**

```text
ID: RL-CUA3-002
Run at (UTC): 2026-12-02T03:58:11Z; 42 / 42 checks pass (PAB 4 x true on both buckets, logging target and prefix,
  ownership, versioning, encryption, lifecycle, both bucket policies, unsigned TLS request to the virtual-hosted endpoint)
Log delivery: pending at first; confirmed 2026-12-16T05:15:55Z (201 log objects; RL-LOGS-001). The Log_Bucket
  DenyInsecureTransport statement does not block delivery
```

**RL-CLOUDTRAIL-001**

```text
ID: RL-CLOUDTRAIL-001
Spacelift run ID: 01M8TDN5YX1MYHQCN11H1T4AXM (CU-A3 tracked run)
Window (UTC): 2026-12-02T03:42:02Z .. 03:53:38Z
S3 bucket-configuration writes by Apply_Role session: 18 (15 succeeded, 3 OperationAborted retries); all 15 resources covered
S3 bucket-configuration writes by <ADMIN_IAM_USER>: 0 (us-west-2 and us-east-1)
Private output SHA-256: 2d3924732a5f8efdda8662e663c5eba1a9d046f40e8db880c1c4621d368f4b19
Other: no write to Legacy_Bucket; no IAM write; the Plan_Role IAM reads appear in us-east-1 only. The lookup by the bare
  run ID returned 0 events; the session name is <run-id>@<stack>@<account-name> (CloudTrail evidence section)
Verdict: pass; Event History copy expires 2027-03-02
```

**RL-MIGRATE-001: content migration (task 10.1)**

```text
ID: RL-MIGRATE-001
Run at (UTC): 2026-12-02T04:20:00Z to 04:20:07Z, owner-approved; account guard passed
Pre-checks: Content_Bucket PAB 4 x true, 0 versions, BucketOwnerEnforced, AES256, versioning on, deny-only policy
Copied: crgomez-seceng-ir.pdf -> docs/resume.pdf (221604 bytes, application/pdf, max-age=3600, inline; filename=
  "carlos-gomez-resume.pdf"); hero-banner.png -> img/hero-banner.png (1112252, image/png, max-age=604800);
  amplify.png -> img/favicon.png (15651, image/png, max-age=604800); Canary_Object docs/access-canary.txt (62, text/plain)
Checksums: source, upload, and head-object SHA-256 equal for all three
Anonymous direct GET before CU-A4: 403 for the resume, the canary, and the hero image
```

**RL-MIGRATE-002: content migration gate (task 10.2)**

```text
ID: RL-MIGRATE-002
Run at (UTC): 2026-12-02T04:23Z; 38 / 38 checks pass
Versions: Content_Bucket 4 versions, 0 delete markers; Legacy_Bucket sources unchanged; history stays in Legacy_Bucket (R4.9)
Negative_Access_Test inputs: current version of each published key recorded in Operator Records
```

**RL-CUA4-001: CU-A4 preparation and pull request (task 11.1)**

```text
ID: RL-CUA4-001
Cloudflare IPv4 re-check: 15 prefixes, set equal to tf-files/cloudflare-ipv4.json
Rebase: signed rebase onto c30707b5; conflict in s3_content.tf resolved to one policy resource and one data source with
  three statements; separate signed commit 7a50e6f6 for the can(s.NotResource) precondition filter (DV-8); local
  simulation: true with three statements, false without the NotResource Deny
Local checks: fmt, init, validate pass; lock file unchanged; scans: no new finding
PR #21 opened by the owner's push script; Proposed_Run 01M8TGXYGSRRRF723DWRQDSVAW: 0 to add, 1 to change, 0 to destroy
Greptile Security P2: duplicate drift issues from overlapping runs; fixed by the range-drift concurrency group (commit
  72a22f68, DV-10); Proposed_Run 01M8THY462DMZ40PTFENECC83R: same plan; checks success; threads resolved
Finding: Spacelift has no plan-JSON export (DV-9)
```

**RL-CUA4-002: CU-A4 merged before the plan-JSON export (tasks 11.2 and 11.4)**

```text
ID: RL-CUA4-002
Merged at (UTC): 2026-12-02T05:14:56Z by the owner (merge ca21fa5d), before task 11.2
Hook script: stopped at its open-PR guard on 2026-12-06T22:54Z before changing anything
Deviation (owner "go"): plan JSON rebuilt from Run.changesV3 PLAN for Proposed_Run 2 and the tracked run; each changes
  exactly aws_s3_bucket_policy.content (.policy, 1 -> 3 statements), and both planned documents are identical
Tracked run: 01M8TJTVK22A9ES3JA96PA32K7 confirmed 05:17:26Z by the owner, "0 added, 1 changed, 0 destroyed"
Dependent Cloudflare run 01M8TJTVMBA9DD2F6CGT2K7204: no changes
Consequence: the task 11.3 inspection ran after the apply; task 11.4 now says "do not merge before 11.3 passes"
```

**RL-SCAN-CUA4-001**

```text
ID: RL-SCAN-CUA4-001
Change_Unit / configuration state: CU-A4 plan JSON (rebuilt, DV-9) and static tf-files/ at ca21fa5d (interim)
checkov version / trivy version: 3.4.5 / 0.76.2
Findings: CKV_AWS_70 aws_s3_bucket_policy.content permitted (D-1, R13.13); CKV_AWS_54, CKV_AWS_56, AWS-0087, AWS-0093 on
  the Legacy PAB interim (expire at CU-A5); AWS-0089, AWS-0132, AWS-0320 on Legacy_Bucket and AWS-0132 on the Content_Bucket
  SSE permitted; no new check ID
CKV_AWS_283 on planned Content_Bucket policy: not fired (not evaluated on the plan JSON; passed on the static document)
New exclusions recorded with reasons: none
Gate: pass for the plan-JSON scope; rebuilt-file basis accepted by the owner 2026-12-16
Rendered-policy inspection (task 11.3): 14 / 14 pass; plan equals the live policy
```

**RL-CUA4-003: CU-A4 policy read-back (task 11.5)**

```text
ID: RL-CUA4-003
Run at (UTC): 2026-12-06T23:09:38Z to 23:09:44Z
Read-back: stored policy equals the planned policy; PAB 4 x true; policy status IsPublic false; Allow and NotResource sets
  equal the 3 committed keys; aws:SourceIp equals the 15 committed prefixes
Anonymous requests from the Operator workstation (address outside every Cloudflare range): 10 / 10 return 403
  AccessDenied (3 published keys, canary, canary and resume with versionId, missing key, list, list versions, plain HTTP)
Result: 9 / 9 checks pass
```

**RL-OAC-CUA4-001: Owner_Access_Check after CU-A4 (task 11.6)**

```text
ID: RL-OAC-CUA4-001
Run label: post-CU-A4
Started (UTC): 2026-12-06T23:07:45Z
Script: the design listing plus four benign changes (fail-closed library check, stdin from /dev/null, unset variables,
  final success line); unchanged through RL-OAC-003
Script SHA-256: 2a18876baf0f9d3349c02995e99f2efea8f2aa3599c3ff1d5cdb5bd7813f9c1b
Assertions / failed: 8 / 0 (6 archive versions exist; owner GetObject of the canary; presigned GET of the canary, 200)
Exit status: 0 (inferred from the success line; the wrapping shell did not capture the code)
DenyInsecureTransport: not triggered (CLI and presigned URL use HTTPS)
```

**RL-SSL-001**

```text
ID: RL-SSL-001
Dashboard mode before CU-C2: Full
ssl_automatic_mode before CU-C2: auto (restore values on rollback: full / auto)
www.crgomez.com origin certificate: verify=0 notAfter=2027-06-23 SAN covers name: yes (re-run 2026-12-07T07:39Z)
crgomez.com (apex, proxied to CloudFront) origin certificate: verify=0 notAfter=2027-06-23 SAN covers name: yes (re-run)
First run (2026-12-06T23:42Z): fail for both names; the Amplify-managed certificate expired 2021-12-15 because its
  validation record was absent from the zone. The sequence halted before the CU-C2 merge; the halt cleared at the re-run
  after the switch to a customer ACM certificate (RL-ACM-001, RL-CUC2A-001). No separate RL-HALT was drafted; the halt
  lasted under one day, so no 14-day review fell due
After apply: www status=200 apex status=302 to www; no 525 or 526 in 12 requests (task 12.5, 2026-12-07T09:06:36Z to 09:07:37Z)
Other: www and apex records are dashboard-managed CNAMEs to the Amplify CloudFront distribution, proxied; the zone has no
  SPF or DMARC record (optional follow-up DV-16 item 2)
```

**RL-ACM-001: customer ACM certificate for the Amplify origin (tasks 12.6 and 12.8)**

```text
ID: RL-ACM-001
Requested at (UTC): 2026-12-07T05:42:16Z, us-east-1, crgomez.com and *.crgomez.com, RSA 2048, DNS validation, one write
  guarded by a send-once marker; no CAA record restricts issuance
Validation: one CNAME for both names, added by CU-C2a; ISSUED 2026-12-07T06:22:55Z, about 2 minutes after the CU-C2a apply
Switch, attempt 1 (06:46:57Z): the owner's script stopped in its snapshot step because the API omits prefix for the apex;
  nothing changed. Script fixed and dry-run tested
Switch (06:51:49Z, owner-run): Amplify domain to CUSTOM with this certificate; AVAILABLE / UPDATE_COMPLETE 06:55:57Z;
  sub-domains unchanged; www 200 and apex 302 throughout
After: certificate in use by the Amplify domain, RenewalEligibility ELIGIBLE, notAfter 2027-06-23; task 12.3 re-run pass
Keep: the CU-C2a record, DNS only, for renewal (R6.17)
```

**RL-CUC2A-001: CU-C2a ACM validation record (task 12.7)**

```text
ID: RL-CUC2A-001
Commit: b6ac8d0d (signed), dns_acm_validation.tf only, +22; validate pass; lock file unchanged; gitleaks: no leaks
PR: crgomez/Terraform-CF-WAF#6 opened 2026-12-07T05:59:17Z by the owner's push script
Proposed_Run: 01M97HBHYBJVS3H6RZYA472N3C, 1 to add, 0 / 0, no import; checks success; Greptile 0 findings
Merged at (UTC): 2026-12-07T06:19:40Z by the owner (merge 22eb3326)
Tracked run: 01M97JGZ2VS9CE3BYKKGZ500AH confirmed 06:20:56Z by the owner, "1 added, 0 changed, 0 destroyed"; the apply
  proves the token's DNS Edit group
DNS: the validation CNAME resolves on public resolvers and is not proxied; www and apex unchanged
Gate: pass; ACM ISSUED (RL-ACM-001)
```

**RL-CUC2-001: CU-C2 SSL/TLS mode (tasks 12.2, 12.4, 12.5)**

```text
ID: RL-CUC2-001
Commit: 6f762050 (signed rebase onto 22eb3326 dropped the stale pre-merge CU-C1 commit); zone_ssl.tf only
Provider review (4.52.10): ssl and ssl_automatic_mode sit inside settings; create records initial_settings and sends only
  configured settings; delete writes back only configured settings that differ
PR: crgomez/Terraform-CF-WAF#7; Proposed_Run 01M97T3YMMQGCKXVAHZKP0NQBE, 1 to add, 0 / 0 (pushed after the 12.3 re-run passed)
Merged at (UTC): 2026-12-07T08:42:33Z by the owner (merge 76d66418)
Tracked run: 01M97TPK8N2JFFMX424RQ8BF45 confirmed 08:43:25Z by the owner, "1 added, 0 changed, 0 destroyed"
State: ssl strict, ssl_automatic_mode custom; initial_settings full / auto, equal to RL-SSL-001
Gate (task 12.5): pass. Correction: the draft's status line still read "not pushed"; it was written before the push
```

**RL-RULES-001**

```text
ID: RL-RULES-001
Recorded at (UTC): 2026-12-10T04:54Z; source: owner dashboard check, look-only (Spacelift tasks unavailable on Free, DV-12)
http_request_cache_settings rules found: none
http_response_headers_transform rules found: none
Cloud Connector rules found: none
Action for each found rule: not applicable
Zone Caching Level (dashboard / API value): Standard / aggressive (pass; basic is "No Query String", simplified is
  "Ignore Query String")
field.crgomez.com in public DNS before CU-C3: NXDOMAIN on two resolvers, so the new record cannot conflict
Limit: the inventory rests on the dashboard view, not API output
```

**RL-CUC3-001: CU-C3 delivery path (tasks 13.3 and 13.4)**

```text
ID: RL-CUC3-001
Commit: 68f1f7cb (signed rebase onto 76d66418 dropped stale commits); delivery.tf only, matches the design block
PR: crgomez/Terraform-CF-WAF#8 opened 2026-12-10T05:01:25Z after RL-RULES-001
Proposed_Run: 01M9F57QQMY4ZBT1RAPN9Z0NMK, 0 to import, 4 to add (field record, Cloud Connector rules, cache ruleset,
  response-header ruleset), 0 / 0; checks success; Greptile 0 findings
Merged at (UTC): 2026-12-10T05:05:19Z by the owner (merge e82d0a75)
Tracked run: 01M9F5EZTRTRCSH7ZC0TD7XGG0 confirmed 05:06:16Z by the owner, "4 added, 0 changed, 0 destroyed"
```

**RL-DELIVERY-001**

```text
ID: RL-DELIVERY-001
Trigger: first configuration (CU-C3)
URL: https://field.crgomez.com/docs/resume.pdf
Purged at (UTC): 2026-12-10T05:13Z (owner, dashboard purge by URL)
Status / length / stored size: 200 / 221604 / 221604 (first fetch MISS, second HIT)
cf-ray present: yes   x-amz-request-id: absent   x-amz-id-2: absent
Zone SSL mode: strict (CU-C3 tracked-run refresh showed no drift on ssl; not re-read through the API)
Also: both images 200 with stored type, Cache-Control, size, and SHA-256; canary 403 AccessDenied, not cached; missing
  key, bucket root, and versionId requests 403; http:// redirects to https:// (301); www 200, apex 302
Note: x-amz-version-id, x-amz-server-side-encryption, and x-amz-bucket-region pass through (DV-16 item 1)
```

**RL-VAR-002: repository variable SYNTHETIC_CHECK_ENABLED (task 13.7)**

```text
ID: RL-VAR-002
Created at (UTC): 2026-12-10T05:31:39Z (owner-approved), after RL-DELIVERY-001 passed
Value: true; read back exactly; the second and last repository variable
```

**RL-DCHK-001: delivery-checks dispatch (task 11.7)**

```text
ID: RL-DCHK-001
Dispatched at (UTC): 2026-12-10T05:42:47Z (owner-approved, once); run 48481619279, success
range-drift: fetched set equals the committed 15 prefixes; no issue created
synthetic: ran and passed for the three Published_Document URLs from a GitHub-hosted runner. Deviation from the task
  text ("synthetic is skipped"): task 13.7 had already enabled it; the owner wanted the runner path tested
```

**RL-ANALYTICS-001**

```text
ID: RL-ANALYTICS-001
Checked at (UTC): 2026-12-10T05:3xZ (owner screenshot of Logs > HTTP requests, filtered to field.crgomez.com)
Per-path request counts for field.crgomez.com available: yes (Free plan)
If no: not applicable; no Requirement 10 criterion 8 limitation statement is needed
Limits: maximum range, retention, and sampling not verified; the counts include 403s, redirects, and Operator tests
```

**RL-CUS1-001: CU-S1 Site repoint (tasks 14.1 to 14.3)**

```text
ID: RL-CUS1-001
Commit: 345fb281 (signed rebase onto ca21fa5d); index.html only, 7 lines changed; output byte-identical to the design script
Checks before push: 7 field.crgomez.com references, 0 s3.us-west-2.amazonaws.com hits in Site files; no download attribute;
  css and js ?v= values unchanged
PR #22 created 2026-12-10T05:58:12Z; tf-gate success x2 ("No file under tf-files/"); Greptile safe to merge
Merged at (UTC): 2026-12-10T06:00:46Z by the owner (merge 93981cd1)
Spacelift: no run (tracked commit unchanged; ignored runs cannot be listed on Free, DV-12)
Amplify: job 72 SUCCEED 06:00:48Z to 06:03:11Z
Verification (06:06:32Z to 06:06:33Z): the three URLs 200 with exact type and size and cf-ray on the first try; deployed
  www HTML has 7 field references and 0 S3 references (differs from the Amplify default domain only by a Cloudflare script)
Window start: 2026-12-10T06:06:33Z (CU-A5 allowed 2026-12-13T06:06:33Z to 2026-12-24T06:06:33Z)
```

**RL-NAT-002**

```text
ID: RL-NAT-002
Run label: post-repoint
Started (UTC): 2026-12-10T06:11:13Z
nat.py SHA-256: 2c4c165649be68b0e840a8ea1ce5d2ce1bc76111bd824bdbfe4be3e91400f458
Assertions / failed: 38 / 0
Report SHA-256 (private): d50aad4123b5805ae70236ad899a4575ee31276256f711d6ab93e6ecb3a3edfd
Exit status: 0
Owner_Access_Check: pass (full mode, RL-OAC-002)
Coverage: the 19 post-phase0 assertions plus Content_Bucket list and list-versions refused, source address outside the
  allowlist, direct and version-specific GETs refused, Delivery_Host published keys (200, type, Cache-Control, size, cf-ray,
  no x-amz-*, disposition, not HIT), Delivery_Host canary refused, scope statement printed
```

**RL-OAC-002: Owner_Access_Check with the second Negative_Access_Test (task 14.5)**

```text
ID: RL-OAC-002
Run label: post-repoint
Started (UTC): 2026-12-10T06:07:55Z
Assertions / failed: 8 / 0
Exit status: 0 (captured under bash); output identical to RL-OAC-CUA4-001
```

**RL-SOCIAL-001: social preview refresh (task 14.6)**

```text
ID: RL-SOCIAL-001
LinkedIn Post Inspector: re-scraped https://crgomez.com/ (owner, 2026-12-10T06:17:40Z, after the CU-S1 deploy); the preview
  renders the image from field.crgomez.com
Facebook: not re-scraped (the owner has no Facebook account). Substitute (DV-13): crawler-UA fetch at 2026-12-10T06:18:52Z;
  og:image, og:image:secure_url, and twitter:image are https://field.crgomez.com/img/hero-banner.png, which returns 200
  image/png 1112252 bytes to both the facebookexternalhit/1.1 and LinkedInBot/1.0 user agents
Correction: the first draft said both tools were used; corrected 2026-12-16 with the owner
Verdict: pass (LinkedIn by Post Inspector; Facebook by the approved substitute)
```

**RL-MONITOR-001: delivery monitoring during the window (task 15.3)**

```text
ID: RL-MONITOR-001
Checked at (UTC): 2026-12-16T05:16Z
delivery-checks: one successful scheduled run on every UTC date from 2026-12-10 to 2026-12-15 (runs start 15 to 22 hours
  after the 13:17 UTC slot); 0 issues
Spot-check: the three Delivery_Host URLs 200 with type, size, and cf-ray, no x-amz request headers; canary 403; www 200 with
  7 field references; apex 302
Spacelift: not read (spacectl session expired); both tracked branch heads unchanged since 2026-12-10
Verdict: pass; no Requirement 8 criterion 5 trigger
```

**RL-LOGS-001: first log-delivery observation (task 15.2)**

```text
ID: RL-LOGS-001
Run at (UTC): 2026-12-16T05:15:29Z (due from 2026-12-11T05:13Z)
Delivery: 201 log objects, 313 records from 2026-12-02T03:47:32Z to 2026-12-16T00:00:32Z
Purged request found: 2026-12-10T05:18:11Z, Cloudflare address, anonymous GET docs/resume.pdf, 200, 221604 bytes
Anomaly scan: anonymous 2xx from a non-Cloudflare address: 0; 2xx on an unpublished key: only owner-signed canary checks;
  two anonymous bucket probes from internet addresses were denied
Helper note: the design helper prints every 2xx outside the allowlist, so the owner's signed requests and the Spacelift
  role reads appear (169 records, all IAM-signed); none is anonymous, so none shows an Edge bypass
Cloudflare origin fetches arrive over TLS 1.3 (93 / 93)
Verdict: pass
```

**RL-ACCEPT-001**

```text
ID: RL-ACCEPT-001
Statement: as recorded under "Recorded decisions and statements"; at CU-A5, crgomez-security-engineer.pdf (superseded by
  a newer document at Delivery_Host), hero-banner.png, and amplify.png (same bytes at Delivery_Host) change from 200 to 403
Accepted by: owner
Accepted at (UTC), before CU-A5 merged: 2026-12-16T05:40:17Z
Preconditions: window open; interim policy copy present (R8.1); LinkedIn re-scrape 2026-12-16 shows the preview from the
  2026-12-10 scrape of field.crgomez.com; Facebook by crawler-UA substitute, preview image 200 and SHA-256 equal to the
  migrated object (R8.2, DV-13); delivery monitoring and log delivery pass
```

**RL-CUA5-001: CU-A5 final lockdown (tasks 15.4 and 15.5)**

```text
ID: RL-CUA5-001
Commit: 41d4ad94 (signed rebase onto 93981cd1 dropped stale and superseded commits); tf-files/s3.tf only, +4 -36
Scans: checkov 82 passed, 0 failed; trivy only the permitted findings; interim exclusions gone
PR #23 opened 2026-12-10T06:30:08Z as a draft; the owner marked it ready at 06:35:48Z and decided to leave it ready and not
  merge before the window and RL-ACCEPT
Proposed_Run: 01M9FAA666FS6J60JHZY2XYHR5, 0 to add, 1 to change, 1 to destroy; tf-gate waited for it and passed
Merged at (UTC): 2026-12-16T05:45:21Z by the owner (merge 20d2269b), inside the window and after RL-ACCEPT-001
Tracked run: 01M9YP4KSK1HE4MG80WW71TMMN confirmed 05:46:54Z by the owner, "0 added, 1 changed, 1 destroyed";
  dependent Cloudflare run 01M9YP4KVB91P622SVXGAN5YMA: no changes
After: Legacy_Bucket has no policy and PAB 4 x true; the three former Retained_Object URLs return 403; Delivery_Host and
  the Site unchanged
```

**RL-LOCKDOWN-001: final lockdown read-back (task 15.6)**

```text
ID: RL-LOCKDOWN-001
Run at (UTC): 2026-12-16T06:01:26Z; design script, exit 0
Result: "PASS: no Legacy_Bucket policy; all four PAB flags true"; ACL owner-only; versioning enabled; Legacy_State_Bucket
  unchanged (PAB 4 x true, no policy, BucketOwnerEnforced)
```

**RL-NAT-003**

```text
ID: RL-NAT-003
Run label: post-lockdown
Started (UTC): 2026-12-16T06:02:56Z
nat.py SHA-256: 2c4c165649be68b0e840a8ea1ce5d2ce1bc76111bd824bdbfe4be3e91400f458
Assertions / failed: 38 / 0
Report SHA-256 (private): a4cda60307cd85056ec141a1270d61532b334915814353a4134b04a299aed68d
Exit status: 0
Owner_Access_Check: pass (full mode, RL-OAC-003)
Coverage: as RL-NAT-002, with R8.4 replacing R1.6: all 17 Legacy_Bucket requests, including the three Retained_Objects, 403
```

**RL-OAC-003: Owner_Access_Check with the third Negative_Access_Test (task 15.8)**

```text
ID: RL-OAC-003
Run label: post-lockdown
Started (UTC): 2026-12-16T06:02:12Z
Assertions / failed: 8 / 0
Exit status: 0 (captured under bash); the Legacy_Bucket PAB does not block the owner's signed reads of archive versions
```

Closing evidence (task 17):

**RL-CLOUDTRAIL-002**

```text
ID: RL-CLOUDTRAIL-002
Spacelift run ID: 01M9YP4KSK1HE4MG80WW71TMMN (CU-A5 tracked run)
Window (UTC): 2026-12-16T05:42:05Z .. 05:52:33Z
S3 bucket-configuration writes by Apply_Role session: 2 (DeleteBucketPolicy and PutBucketPublicAccessBlock on
  crgomez.com, both succeeded)
S3 bucket-configuration writes by <ADMIN_IAM_USER>: 0 (us-west-2 and us-east-1)
Private output SHA-256: 684e5ce7b7b7f2faac0c650b9ece95e3ebecc79352fd6300afe2a2d72d21814a
Other: no write to Content_Bucket or Log_Bucket; no IAM write; CU-A3 capture still present with the same SHA-256
Verdict: pass; Event History copy expires 2027-03-16
```

**RL-SCAN-001**

```text
ID: RL-SCAN-001
Change_Unit / configuration state: final, master 20d2269b after CU-A5
checkov version / trivy version: 3.4.5 / 0.76.2 (gitleaks 8.30.1: no leaks)
Findings: required-zero list (CKV_AWS_283, AWS-0086, AWS-0087, AWS-0091, AWS-0092, AWS-0093, AWS-0094) all zero;
  AWS-0089, AWS-0132, AWS-0320 on Legacy_Bucket and AWS-0132 on the Content_Bucket SSE permitted; CKV_AWS_54, CKV_AWS_56
  pass (interim exclusions expired); no "public-read" in tf-files/
CKV_AWS_283 on planned Content_Bucket policy: not fired
New exclusions recorded with reasons: none (CKV_AWS_70 confirmed in RL-SCAN-CUA4-001)
Gate: pass (checkov 82 passed, 0 failed; trivy 4 permitted findings)
```

**RL-BRANCH-CLEANUP-002: branch and worktree cleanup before DOC-2**

```text
ID: RL-BRANCH-CLEANUP-002
Run at (UTC): 2026-12-16T06:33:29Z to 06:35:30Z, owner-approved
Remote: 8 merged Change_Unit branches deleted (5 in AmplifyAppResume, 3 in Terraform-CF-WAF), each guarded and read back 404;
  one unmerged branch outside this spec deleted after a bundle backup was kept in Operator Records
Local: merged branches, fully contained pre-rebase backups, and their worktrees removed; a damaged worktree pruned; two
  backups that hold a superseded CU-A4 commit kept
```

Close-out (task 19.1 and follow-ups, DOC-3):

**RL-DOC2-001: DOC-2 authored, merged, and audited (tasks 17.3 and 17.4)**

```text
ID: RL-DOC2-001
Authored at (UTC): 2026-12-16T07:10Z; one signed commit 120999ac on 20d2269b, spec files only (3 files, +1491 -271)
Scans before the push: redaction scan clean; gitleaks flagged one file hash as a generic key (false positive), the line
  was rephrased, then no leaks
PR: #24, merged 2026-12-16T07:31:57Z by the owner (merge 298edfa4, verified), before the pre-merge check ran
Post-merge audit (2026-12-16T07:45:24Z, read-only): head 120999ac verified; only the three spec files changed; branch
  protection on master unchanged; tf-gate success x2 ("No file under tf-files/"); CodeQL, Greptile Review (0 comments),
  and Greptile Security (safe) success; no AWS_Stack run for the merge commit; Amplify job 74 SUCCEED; www 200 with
  7 field references; the spec files are not served (404)
Redaction audit of the merged files: no excluded identifier; the only 12-digit numbers are the two GitHub check-run IDs
  already in tf-gate.yml and a run of digits inside a SHA-256 digest; gitleaks: no leaks
Leak: none; no follow-up pull request needed
```

**RL-CUA6-001: CU-A6 Legacy_State_Bucket retention (task 19.1)**

```text
ID: RL-CUA6-001
Recorded at (UTC): 2026-12-20T21:20Z (authoring) to 22:00Z (post-apply read-back)
Before: versioning Enabled, PAB 4 x true, SSE AES256, no lifecycle configuration, no bucket policy; one key,
  crgomez/terraform.tfstate, with 5 versions and 0 delete markers: the current version (2022-07-04, equal to the
  Operator Records snapshot) and 4 noncurrent versions from 2022 that Operator Records do not hold
Commit: 17b463af (signed) on 298edfa4; tf-files/s3_state_retention.tf (+137), tf-files/spacelift-iam.json (+1 -1)
Local checks (Terraform 1.5.7, aws 6.73.0): fmt, init -backend=false, validate pass; lock file unchanged; date
  "2026-12-29" fails validate (research finding 17); local plan without a backend: 4 to import, 1 to add, 0 / 0, with
  no diff on the imports; the rendered role policies equal the documents applied out of band
Scans: checkov 88 passed, 0 failed; trivy required-zero list empty; new AWS-0089 and AWS-0320 on
  aws_s3_bucket.legacy_state (admitted by D-5); AWS-0132 on its SSE (permitted); gitleaks: no leaks
Owner decision 2026-12-20 ("option 1"): D-4, D-5, DV-17; R13.4 treated as not binding
Role update (R15.11, owner credentials, out of band): both inline policies at 21:38:53Z and 21:38:54Z; read back equal
  to the rendered documents; trust policies unchanged
PR #25 opened 21:39:16Z as a draft; marked ready by the owner at 21:40:21Z
Proposed_Run: 01MAAPA1K5MZTHW3YZEZKRCHZV, 4 to import, 1 to add, 0 / 0, no IAM change; checks success
  (spacelift/crgomez-aws, tf-gate x2, CodeQL, Greptile Review 0 comments, Greptile Security safe)
Merged at (UTC): 2026-12-20T21:47:16Z by the owner (merge e0e59748, verified)
Tracked run: 01MAAPRSH4T786WM29YX84ZP6Y confirmed 21:49:44Z by the owner, "4 imported, 1 added, 0 changed,
  0 destroyed"; dependent Cloudflare run 01MAAPRSJ486PXVB3FCV4ZV5AA: no changes
DV-17: applies (confirmed before 2026-12-28T19:45Z)
Read-back (21:56:27Z): lifecycle equals the plan (3 rules); head-object reports expiry 2026-12-29 by rule
  expire-legacy-state; PAB, versioning, and SSE unchanged; still 5 versions and 0 delete markers
Completion check (21:57:59Z): not done (5 versions, 0 delete markers); task 19.1 stays open
```

**RL-CLOUDTRAIL-003**

```text
ID: RL-CLOUDTRAIL-003
Spacelift run ID: 01MAAPRSH4T786WM29YX84ZP6Y (CU-A6 tracked run)
Window (UTC): 2026-12-20T21:44:56Z .. 21:56:21Z
S3 bucket-configuration writes by Apply_Role session: 1 (PutBucketLifecycle on crgomez.com-state, succeeded); the
  one expected write is covered
S3 bucket-configuration writes by <ADMIN_IAM_USER>: 0 (us-west-2 and us-east-1)
Private output SHA-256: 10bb4cd81a3021d13f25556e89c3d1f921806df1cf0d65d8ce36aead74c34cd8
Other: no other S3 write by any identity and no IAM write in the window; the out-of-band role update (R15.11, D-4) by
  <ADMIN_IAM_USER> at 21:38:53Z and 21:38:54Z, before the window, is recorded separately in the same capture
Verdict: pass; Event History copy expires 2027-03-20
```

**RL-LOGS-002: first recurring Log_Bucket review (task 19.2)**

```text
ID: RL-LOGS-002
Run at (UTC): 2026-12-20T22:06Z; previous review RL-LOGS-001 (2026-12-16)
Period: records from 2026-12-16T00:00Z to 2026-12-20T19:15Z; 92 new log objects; 136 records, 0 unparsed
Write operations by any requester: 0
Anomaly scan: anonymous 2xx or 304 from a non-Cloudflare address: 0; anonymous 2xx on an unpublished key: 0 (canary,
  robots.txt, favicon.ico, and bucket listing: 403 only); signed write by an unexpected principal: 0
R10.6 helper output: 57 records with a 2xx from outside the allowlist, all IAM-signed (owner CLI checks, the Spacelift
  plan role during the CU-A5 tracked run, the Resource Explorer service role); none anonymous, so none shows an Edge
  bypass. Three anonymous bucket-level probes from internet addresses were denied
Published keys: origin fetches low and steady; origin logs count only Edge cache misses and revalidations, so they give
  a lower bound on downloads
Verdict: pass. Next review due: 2027-01-19
```

**RL-AMPLIFY-001: Amplify PR previews off at close-out (DV-14)**

```text
ID: RL-AMPLIFY-001
Recorded at (UTC): 2026-12-20T22:10Z; owner approval 2026-12-20
Before (read-only, 22:08:10Z): branch master, stage PRODUCTION, PR previews on, PR environment prod
Change: one update-branch call that turns off only the PR preview setting; read-back must show every other branch field
  unchanged (update time ignored) and www 200 with 7 field references
Status: done. The owner ran the prepared script with a send-once marker; call sent 2026-12-20T22:34:14Z
After (22:34:19Z): PR previews off; read-back pass, the only changed field is the PR preview setting; www 200 with 7
  field references
Rollback: the same call with PR previews on
```

**RL-BRANCH-CLEANUP-003: branch and worktree cleanup at close-out**

```text
ID: RL-BRANCH-CLEANUP-003
Run at (UTC): 2026-12-20T22:10Z, owner-approved
Remote: doc-2-amendments (PR #24) and cu-a6-state-retention (PR #25) pass the RL-BRANCH-CLEANUP-002 guards (behind
  master, merged PR with that head, no open PR, not default, not protected); heads recorded. Delete done by the
  owner; verified 2026-12-20T22:42Z: both refs return HTTP 404, no open PR; the stale remote-tracking refs were
  deleted locally
Local: both worktrees removed without force and both branches deleted (heads are ancestors of master); the two
  pre-rebase backups that held the superseded CU-A4 commit were written to a verified git bundle in Operator Records,
  then deleted
Kept: the unredacted DOC-1 branch, the local backup of the deleted outside-spec branch, and the NAT worktree; the main
  checkout's branch and files untouched
```
