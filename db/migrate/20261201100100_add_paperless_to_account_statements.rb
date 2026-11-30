class AddPaperlessToAccountStatements < ActiveRecord::Migration[8.1]
  def up
    change_table :account_statements, bulk: true do |t|
      t.bigint :paperless_document_id
      t.datetime :paperless_modified_at
      t.datetime :paperless_synced_at
      # Set when the document disappears from Paperless; the statement is kept.
      t.datetime :paperless_missing_at
      # Push of a Sure upload: pending (awaiting upload), queued (task running), failed (gave up).
      t.string :paperless_push_state
      t.string :paperless_task_id
      t.string :paperless_push_error, limit: 500
    end

    add_index :account_statements, [ :family_id, :paperless_document_id ],
              unique: true, where: "paperless_document_id IS NOT NULL",
              name: "index_account_statements_on_family_paperless_document"
    add_index :account_statements, [ :family_id, :paperless_push_state ],
              where: "paperless_push_state IS NOT NULL",
              name: "index_account_statements_on_family_paperless_push_state"

    remove_check_constraint :account_statements, name: "chk_account_statements_source"
    add_check_constraint :account_statements, "source IN ('manual_upload', 'paperless')", name: "chk_account_statements_source"
    # A Paperless document is not stored in Sure, so Sure's upload size limit does not apply to it.
    remove_check_constraint :account_statements, name: "chk_account_statements_byte_size_max"
    add_check_constraint :account_statements, "byte_size <= 26214400 OR source = 'paperless'", name: "chk_account_statements_byte_size_max"
    add_check_constraint :account_statements,
                         "paperless_push_state IS NULL OR paperless_push_state IN ('pending', 'queued', 'failed')",
                         name: "chk_account_statements_paperless_push_state"
  end

  def down
    remove_check_constraint :account_statements, name: "chk_account_statements_paperless_push_state"
    remove_check_constraint :account_statements, name: "chk_account_statements_source"
    execute "DELETE FROM account_statements WHERE source = 'paperless'"
    remove_check_constraint :account_statements, name: "chk_account_statements_byte_size_max"
    add_check_constraint :account_statements, "byte_size <= 26214400", name: "chk_account_statements_byte_size_max"
    add_check_constraint :account_statements, "source = 'manual_upload'", name: "chk_account_statements_source"

    remove_index :account_statements, name: "index_account_statements_on_family_paperless_push_state"
    remove_index :account_statements, name: "index_account_statements_on_family_paperless_document"
    change_table :account_statements, bulk: true do |t|
      t.remove :paperless_document_id, :paperless_modified_at, :paperless_synced_at, :paperless_missing_at,
               :paperless_push_state, :paperless_task_id, :paperless_push_error
    end
  end
end
