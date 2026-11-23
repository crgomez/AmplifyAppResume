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

  # Ordering for a CU-A5 revert (Requirement 8 criterion 5): the PAB update to
  # false must finish before PutBucketPolicy re-applies the interim grant.
  depends_on = [aws_s3_bucket_public_access_block.legacy]
}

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
