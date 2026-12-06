output "role_arn" {
  description = "Exact reader role ARN for separately reviewed broker vending."
  value       = aws_iam_role.reader.arn
  sensitive   = true
}
