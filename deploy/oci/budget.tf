# SPDX-License-Identifier: MIT
# Emails when a month's spending reaches budget_amount, or is forecast to.
# It is an alert, not a cap: nothing is switched off.

resource "oci_budget_budget" "guard" {
  compartment_id = var.tenancy_ocid # budgets can only be made in the root compartment
  amount         = var.budget_amount
  reset_period   = "MONTHLY"
  target_type    = "COMPARTMENT"
  targets        = [var.compartment_ocid]
  display_name   = "ssx3-lobby-cost-guard"
}

resource "oci_budget_alert_rule" "actual" {
  budget_id      = oci_budget_budget.guard.id
  type           = "ACTUAL"
  threshold      = 100
  threshold_type = "PERCENTAGE"
  display_name   = "ssx3-lobby-actual-spend"
  recipients     = var.budget_alert_email
  message        = "SSX 3 lobby: this month's spending reached the budget."
}

resource "oci_budget_alert_rule" "forecast" {
  budget_id      = oci_budget_budget.guard.id
  type           = "FORECAST"
  threshold      = 100
  threshold_type = "PERCENTAGE"
  display_name   = "ssx3-lobby-forecast-spend"
  recipients     = var.budget_alert_email
  message        = "SSX 3 lobby: this month's spending is forecast to pass the budget."
}
