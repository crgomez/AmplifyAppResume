# Carlos R. Gomez · Portfolio

**A security engineer's personal site, run like production infrastructure.**

[**Live site**](https://www.crgomez.com) · [LinkedIn](https://www.linkedin.com/in/cgomezsystemadmin/) · [GitHub](https://github.com/crgomez)

This repository is both my portfolio site and the platform that runs it. The site is plain HTML, CSS and JavaScript. The platform around it is built the way I'd want any production system to work: private storage, least-privilege automation, and infrastructure changes that are planned in a pull request and applied only after review.

## Releases

| Version | Date | Milestone | What shipped |
|---|---|---|---|
| **v1** | 2020–2026 | Original site | Static page on Amplify. Resume and images linked from a public S3 bucket anyone could list; the build published nearly everything in the repository, including the Terraform; Cloudflare changes applied automatically on every push with a long-lived token. |
| **v2.0** | Nov 2026 | Lockdown | Closed public listing on the old bucket and removed files the site no longer used, before any other change. |
| **v2.1** | Nov–Dec 2026 | Pipeline | Terraform for AWS and Cloudflare moved to Spacelift. AWS plans and applies use separate roles with short-lived credentials; Cloudflare uses one zone-scoped, long-lived API token held as a write-only Spacelift secret. Terraform Cloud and its auto-apply workflow retired. Branch protection, signed commits and a required plan check on every pull request. |
| **v2.2** | Dec 2026 | Private delivery | New private bucket readable only by Cloudflare, only for the published files, only over TLS. Files served from `field.crgomez.com`. The build now publishes an allowlist. TLS verified end to end. Daily delivery checks and an alert if Cloudflare's published IP ranges change. |
| **v2.3** | Dec 2026 | Final lockdown | The old bucket made fully private. Infrastructure-code scans clean, with the few remaining exceptions documented. Requirements, design and run log published. |
| **v2.4** | Dec 2026 | Retention and close-out | Rollback copies expired by S3 lifecycle rules declared in Terraform. |

**Next**
- Removing leftover build configuration from the original site.
- Review rules for the automated code review, committed to the repository.

## Architecture

```mermaid
flowchart LR
  V[Visitor] --> CF[Cloudflare]
  CF -- "www.crgomez.com" --> AMP[AWS Amplify]
  CF -- "field.crgomez.com" --> S3[(Private S3 bucket)]
```

- **Site:** `www.crgomez.com` is built by Amplify from an allowlist in `amplify.yml`, so only the site files are ever published. `crgomez.com` redirects to `www`.
- **Files:** the resume and images live at `field.crgomez.com` (`/docs/resume.pdf`, `/img/hero-banner.png`, `/img/favicon.png`). Cloudflare fetches them over HTTPS from a bucket that isn't publicly readable.

## Security controls

| Area | Control |
|---|---|
| Storage | No public S3 buckets. The content bucket allows reads only from Cloudflare, only for the published files, and only over TLS. Access is logged. |
| Transport | TLS is verified end to end, from the visitor to Cloudflare and from Cloudflare to the origin. |
| Publishing | Amplify publishes an allowlist, so repository internals are never served. |
| Automation | AWS: separate plan (read-only) and apply roles with short-lived credentials; CI can't change IAM or read or write objects. Cloudflare: one zone-scoped API token for plans and applies, stored as a write-only Spacelift secret. |
| Change control | Pull requests with signed commits, a required Terraform plan check, and human-confirmed infrastructure applies. |
| Verification | Tests that confirm blocked requests are actually blocked, run at each stage of the rollout; infrastructure-code and secret scanning (checkov, trivy, gitleaks); daily synthetic checks; and an alert if Cloudflare's IP ranges change. |

## How a change ships

1. Open a pull request with signed commits.
2. A required check runs a Terraform plan whenever infrastructure code changes. CodeQL and an automated code and security review also run on every pull request.
3. Merge once checks pass and review threads are resolved.
4. Infrastructure changes wait in Spacelift until the plan is confirmed. Site changes go live through Amplify on merge.

The AWS configuration is in `tf-files/`. The Cloudflare configuration lives in a separate private repository and follows the same process.

### AI-assisted review

Every pull request also gets an automated code and security review from [Greptile](https://www.greptile.com/). Its findings are advisory, but branch protection requires every review thread to be resolved before merge, so each one gets either a fix or a written answer. During this build it caught a way to skip the required infrastructure check, buckets that still accepted plain HTTP, and a race in the drift alert. All three were fixed before merge.

## Repository layout

```text
.
├── index.html            # Portfolio page
├── minimalist-sample.html
├── css/                  # main.css and the design system
├── js/scripts.js         # Preloader and mobile navigation
├── amplify.yml           # Build allowlist
├── tf-files/             # Terraform for the AWS side
├── .github/workflows/    # tf-gate, delivery-checks
└── .kiro/specs/          # Detailed requirements, design and run log
```

## Security

Found a security issue in the site or this repository? Please report it privately through [GitHub's vulnerability reporting](https://github.com/crgomez/AmplifyAppResume/security/advisories/new) rather than opening an issue. See [SECURITY.md](SECURITY.md).

**Status:** maintained personal site. Issues and security reports are welcome; pull requests from others aren't being accepted.

## Built with

![AWS Amplify](https://img.shields.io/badge/AWS%20Amplify-F90?logo=awsamplify&logoColor=fff)
![Amazon S3](https://img.shields.io/badge/Amazon%20S3-569A31?logo=amazons3&logoColor=fff)
![Cloudflare](https://img.shields.io/badge/Cloudflare-F38020?logo=cloudflare&logoColor=fff)
![Terraform](https://img.shields.io/badge/Terraform-844FBA?logo=terraform&logoColor=fff)
![Spacelift](https://img.shields.io/badge/Spacelift-7B61FF)
![GitHub Actions](https://img.shields.io/badge/GitHub%20Actions-2088FF?logo=githubactions&logoColor=fff)

Icons by [Font Awesome](https://fontawesome.com/); fonts from [Google Fonts](https://fonts.google.com/).

## License

© 2026 Carlos R. Gomez. All rights reserved.
