resource "aws_s3_bucket" "crgomez_imgs" {
  bucket = var.bucket_name
}

resource "aws_s3_bucket_versioning" "versioning_control" {
  bucket = aws_s3_bucket.crgomez_imgs.id
  versioning_configuration {
    status = "Enabled"
  }
}

# Requirement 8 criterion 3 and Requirement 13 criterion 3: final lockdown.
# No bucket policy resource targets this bucket.
resource "aws_s3_bucket_public_access_block" "legacy" {
  bucket                  = aws_s3_bucket.crgomez_imgs.id
  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
}

# Requirement 13 criterion 3: standalone ACL resource
resource "aws_s3_bucket_acl" "legacy" {
  bucket = aws_s3_bucket.crgomez_imgs.id
  acl    = "private"
}
