# AmplifyAppResume

Portfolio and resume site for **Carlos R. Gomez**, Senior Security Engineer, at **[www.crgomez.com](https://www.crgomez.com)**.

[![LinkedIn](https://img.shields.io/badge/LinkedIn-0A66C2?logo=linkedin&logoColor=fff&style=for-the-badge)](https://www.linkedin.com/in/cgomezsystemadmin/)
[![GitHub](https://img.shields.io/badge/GitHub-181717?logo=github&logoColor=fff&style=for-the-badge)](https://github.com/crgomez)

The site itself is plain HTML, CSS and JavaScript. Around it, this repository is a small, working example of how I like infrastructure to be run: private storage, least-privilege automation, and every infrastructure change reviewed, planned and confirmed before it's applied.

## How it's built

```mermaid
flowchart LR
  V[Visitor] --> CF[Cloudflare]
  CF -- "www / apex" --> AMP[AWS Amplify Hosting]
  CF -- "field.crgomez.com<br/>Cloud Connector, HTTPS" --> S3[(Private S3 bucket)]
  S3 -. access logs .-> LOGS[(Log bucket)]
```

- **Site:** `www.crgomez.com` is served by AWS Amplify behind Cloudflare; `crgomez.com` redirects to it. `amplify.yml` publishes an allowlist (`index.html`, `minimalist-sample.html`, `css/`, `js/`), so nothing else in the repository is ever served.
- **Documents and images:** the resume and site images come from `https://field.crgomez.com/` (`/docs/resume.pdf`, `/img/hero-banner.png`, `/img/favicon.png`). Cloudflare fetches them over HTTPS from a private S3 bucket whose policy:
  - allows reads only from Cloudflare's IPv4 ranges, and only for the published keys listed in `tf-files/published-documents.json`;
  - denies anonymous reads of anything else, and denies any request that isn't over TLS.
  Server access logs go to a separate log bucket.
- **TLS:** Cloudflare runs in Full (strict) mode, so the connection to the origin is verified as well as the one to the visitor.

## Security design

- **No public S3.** The bucket the site originally used is now fully private: no bucket policy, and all four Block Public Access settings on.
- **Least-privilege automation.** Spacelift plans with a read-only AWS role and applies with a separate role that can change S3 bucket configuration only. It can't read or write objects or change IAM. Both roles are assumed per run; CI holds no long-lived AWS keys.
- **Reviewed, gated changes.** Every change to `master` goes through a pull request with signed commits. Changes under `tf-files/` must pass the `tf-gate` check, which requires a successful Spacelift plan. Applies run only after a person confirms the plan.
- **Scanning.** checkov, trivy and gitleaks are run against the Terraform as part of each infrastructure change (locally, not as CI jobs). Remaining findings are documented exceptions with reasons in the spec.
- **Monitoring.** The `delivery-checks` workflow runs daily: it checks the three published URLs end to end, and opens an issue if Cloudflare's published IP ranges drift from the ones the bucket policy allows.
- **Retention.** The pre-migration Terraform state copy is expired by an S3 lifecycle rule declared in Terraform, and access logs expire after 90 days.

## How changes ship

1. Open a pull request with signed commits.
2. Checks run: `tf-gate` (and a Spacelift plan when `tf-files/` changes), CodeQL, and an automated code and security review.
3. Merge after the checks pass and review conversations are resolved.
4. Infrastructure changes wait in Spacelift as a tracked run until the plan is confirmed. Site files (`index.html`, `css/`, `js/`) are built and published by Amplify as soon as the merge lands.

The AWS side lives in `tf-files/` in this repository. The Cloudflare side (DNS, TLS, Cloud Connector, cache, header and firewall rules) is managed the same way from a separate private repository.

## The case study

[`.kiro/specs/cloudflare-s3-asset-delivery/`](.kiro/specs/cloudflare-s3-asset-delivery/) documents the move from public S3 links to this design: requirements, design decisions and their trade-offs, the task plan, and a redacted run log of how each step was verified.

## Repository layout

```text
.
├── index.html                # Portfolio page
├── minimalist-sample.html    # Design prototype
├── css/                      # main.css and design-system/ (tokens, base, components, utilities)
├── js/scripts.js             # Preloader and mobile navigation
├── amplify.yml               # Amplify build: publishes the allowlisted site files only
├── tf-files/                 # Terraform for the AWS side (S3 buckets and policies, Spacelift roles)
├── .github/workflows/        # tf-gate.yml, delivery-checks.yml
└── .kiro/specs/              # Requirements, design, tasks and run log
```

## Local preview

No build step. To preview exactly what Amplify publishes:

```bash
SITE=$(mktemp -d)
cp index.html minimalist-sample.html "$SITE"/ && cp -R css js "$SITE"/
python3 -m http.server 8000 --bind 127.0.0.1 --directory "$SITE"
```

Then open <http://127.0.0.1:8000>. Icons and fonts load from Font Awesome and Google Fonts, and the resume and images load from `field.crgomez.com`, so the preview needs a network connection.

## Built with

[![AWS Amplify](https://img.shields.io/badge/AWS%20Amplify-F90?logo=awsamplify&logoColor=fff&style=for-the-badge)](https://aws.amazon.com/amplify/)
[![Amazon S3](https://img.shields.io/badge/Amazon%20S3-569A31?logo=amazons3&logoColor=fff&style=for-the-badge)](https://aws.amazon.com/s3/)
[![Cloudflare](https://img.shields.io/badge/Cloudflare-F38020?logo=cloudflare&logoColor=fff&style=for-the-badge)](https://www.cloudflare.com/)
[![Terraform](https://img.shields.io/badge/Terraform-844FBA?logo=terraform&logoColor=fff&style=for-the-badge)](https://developer.hashicorp.com/terraform)
[![Spacelift](https://img.shields.io/badge/Spacelift-7B61FF?style=for-the-badge)](https://spacelift.io/)
[![GitHub Actions](https://img.shields.io/badge/GitHub%20Actions-2088FF?logo=githubactions&logoColor=fff&style=for-the-badge)](https://github.com/features/actions)

Icons by [Font Awesome](https://fontawesome.com/); fonts from [Google Fonts](https://fonts.google.com/).

## License

© 2026 Carlos R. Gomez. All rights reserved.
