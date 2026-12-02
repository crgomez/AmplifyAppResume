# Content_Bucket (Requirement 3) and its key-scoped, origin-restricted policy (Requirement 5, CU-A4).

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

locals {
  published     = jsondecode(file("${path.module}/published-documents.json"))
  published_key = [for d in local.published.documents : d.key]
  published_arn = [for k in local.published_key : "${aws_s3_bucket.content.arn}/${k}"]
  cf_ipv4       = jsondecode(file("${path.module}/cloudflare-ipv4.json")).prefixes # Requirement 5 criterion 4
}

# CU-A3 created this resource with the DenyInsecureTransport statement only (owner decision 2026-12-02,
# Greptile PR #20 P2). CU-A4 adds the Allow and NotResource Deny statements and the preconditions.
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
