# frozen_string_literal: true

json.id stream.id
json.kind stream.kind
json.name stream.name
json.annual_amount stream.annual_amount&.to_f
json.currency stream.currency
json.start_year stream.start_year
json.end_year stream.end_year
json.indexed stream.indexed
json.valued_on stream.valued_on&.iso8601
json.source stream.source
json.account_id stream.account_id
json.created_at stream.created_at&.iso8601
json.updated_at stream.updated_at&.iso8601
