resource "aws_s3_bucket" "iac" {
  bucket = var.bucket

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_public_access_block" "iac" {
  bucket                  = aws_s3_bucket.iac.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "iac" {
  bucket = aws_s3_bucket.iac.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_versioning" "iac" {
  bucket = aws_s3_bucket.iac.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "iac" {
  bucket = aws_s3_bucket.iac.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_policy" "iac" {
  bucket = aws_s3_bucket.iac.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "TLSOnly", Effect = "Deny", Principal = "*", Action = "s3:*"
        Resource  = [aws_s3_bucket.iac.arn, "${aws_s3_bucket.iac.arn}/*"]
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
      {
        Sid       = "WriteOnce", Effect = "Deny", Principal = "*", Action = "s3:PutObject"
        Resource  = ["${aws_s3_bucket.iac.arn}/bundles/*", "${aws_s3_bucket.iac.arn}/plans/*"]
        Condition = { StringNotEquals = { "s3:if-none-match" = "*" } }
      }
    ]
  })
}

resource "aws_s3_bucket_lifecycle_configuration" "plans" {
  bucket     = aws_s3_bucket.iac.id
  depends_on = [aws_s3_bucket_versioning.iac]
  rule {
    id     = "expire-saved-plans"
    status = "Enabled"
    filter {
      prefix = "plans/"
    }
    expiration {
      days = 1
    }
    noncurrent_version_expiration {
      noncurrent_days = 1
    }
  }
  rule {
    id     = "clean-plan-delete-markers"
    status = "Enabled"
    filter {
      prefix = "plans/"
    }
    expiration {
      expired_object_delete_marker = true
    }
  }
}
