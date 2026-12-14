# Replace <account-id> with the value printed by the bootstrap stack (state_bucket output).
bucket = "devops-task-tfstate-<account-id>"
key    = "devops-task/production/terraform.tfstate"
region = "us-east-1"
