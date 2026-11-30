class AddStatementFrequencyToAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :accounts, :statement_frequency, :string, null: false, default: "monthly"
    add_check_constraint :accounts,
                         "statement_frequency IN ('monthly', 'quarterly', 'semiannual', 'annual', 'auto')",
                         name: "chk_accounts_statement_frequency"
  end
end
