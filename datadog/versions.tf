terraform {
  required_version = ">= 1.9"

  required_providers {
    datadog = {
      source  = "DataDog/datadog"
      version = "~> 4.34"
    }
  }
}

# Keys come from DD_API_KEY and DD_APP_KEY in the environment. Only plan and apply need them;
# this directory is written to be read and validated, not applied.
provider "datadog" {
  api_url = var.datadog_api_url
}
