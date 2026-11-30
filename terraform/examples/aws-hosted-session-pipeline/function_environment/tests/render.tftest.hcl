run "supplied_variables_only_while_off" {
  command = plan
  variables {
    variables = { SEARCH_INDEX_ENABLED = "1", OTHER = "x" }
  }
  assert {
    condition     = nonsensitive(output.variables) == tomap({ SEARCH_INDEX_ENABLED = "1", OTHER = "x" })
    error_message = "Off: the environment is exactly the supplied variables, with no skipCurrent key."
  }
  assert {
    condition     = output.variable_count == 2 && output.skip_current == false
    error_message = "Off: two variables, skipCurrent reported off."
  }
}

run "skip_current_on_adds_only_its_key" {
  command = plan
  variables {
    variables            = { SEARCH_INDEX_ENABLED = "1", OTHER = "x" }
    skip_current_enabled = true
  }
  assert {
    condition     = nonsensitive(output.variables) == tomap({ SEARCH_INDEX_ENABLED = "1", OTHER = "x", SEARCH_INDEX_SKIP_CURRENT_ENABLED = "true" })
    error_message = "On: every supplied variable survives and SEARCH_INDEX_SKIP_CURRENT_ENABLED = \"true\" is added."
  }
  assert {
    condition     = output.variable_count == 3 && output.skip_current == true
    error_message = "On: three variables, skipCurrent reported on."
  }
}

run "empty_environment" {
  command = plan
  assert {
    condition     = output.variable_count == 0 && output.skip_current == false
    error_message = "Nothing supplied and skipCurrent off renders an empty environment."
  }
}
