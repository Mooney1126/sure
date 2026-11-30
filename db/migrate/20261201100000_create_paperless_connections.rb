class CreatePaperlessConnections < ActiveRecord::Migration[8.1]
  def change
    create_table :paperless_connections, id: :uuid do |t|
      t.references :family, null: false, foreign_key: true, type: :uuid, index: { unique: true }
      t.string :base_url, null: false, default: "http://paperless-ngx:8000"
      t.text :api_token
      t.boolean :enabled, null: false, default: false
      # Claimed by a running sync so two family syncs never push the same upload twice.
      t.datetime :sync_started_at
      t.datetime :last_synced_at
      t.text :last_error
      t.datetime :last_error_at
      # Discovered Paperless ids (custom fields, tag, document types, API version).
      t.jsonb :metadata, null: false, default: {}
      t.timestamps
    end
  end
end
