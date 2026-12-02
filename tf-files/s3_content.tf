# Content_Bucket (Requirement 3). CU-A3 adds a deny-only bucket policy (TLS); CU-A4 adds the Allow statements.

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

# Owner decision 2026-12-02 (Greptile PR #20 P2): deny non-TLS requests to the Content_Bucket now.
# Deny-only, so S3 does not treat it as public and block_public_policy accepts it.
# CU-A4 adds its Allow and NotResource Deny statements to this same resource and data source.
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
