# frozen_string_literal: true

require "envyable"
require "sequel"

require_relative "../support/helpers/data_clean_up_helper"

environment = ENV["ENV"] || "development"
Envyable.load("config/env.yml", environment)
DB = if environment == "staging"
       require_relative "../support/aws_staging"
       AwsStaging.session(shared_only: true).connect
     else
       Sequel.connect(ENV.fetch("DATABASE_URL", nil))
     end
Helpers::DataCleanUpHelper.new(DB).remove_test_data
