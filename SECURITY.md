# Security policy

Thanks for helping keep this site and repository safe.

## Reporting a vulnerability

Please report security issues privately through [GitHub's private vulnerability reporting](https://github.com/crgomez/AmplifyAppResume/security/advisories/new). Don't open a public issue or pull request for a security problem.

A useful report includes:

- the affected URL, file or workflow;
- the steps to reproduce it;
- what an attacker could do with it.

## Scope

**In scope**

- `www.crgomez.com` and `crgomez.com`
- `field.crgomez.com`
- The code, GitHub Actions workflows and Terraform in this repository

**Out of scope**

- Vulnerabilities in third-party services this site uses (AWS, Cloudflare, GitHub, Spacelift, Font Awesome, Google Fonts). Please report those to the vendor.
- Denial-of-service, load or volumetric testing.
- Social engineering, phishing or physical attacks.
- Reports from automated scanners without a demonstrated impact.
- Missing best-practice settings with no realistic way to exploit them.

## Testing guidelines

- Use the minimum testing needed to show the issue. Don't run high-volume or automated scans against the live site.
- Don't access, change or delete data that isn't yours. If you reach anything that isn't meant to be public, stop and report it.
- Give me a reasonable chance to fix the issue before you disclose it publicly.

## What to expect

This is a personal project, so responses are best effort. I aim to acknowledge reports within a week and to keep you updated until the issue is resolved. There's no bug bounty, but with your permission I'm happy to credit you once a fix is out.

## Supported versions

Only the live site and the `master` branch are supported.
