# Extended Watchers plugin for Redmine
# Copyright (C) 2013-  Massimo Rossello
#
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License
# as published by the Free Software Foundation; either version 3
# of the License, or (at your option) any later version.

# Covering index for the visibility subqueries added by the plugin: they look up
# the issues watched by a user (and its groups), selecting watchable_id.
# Redmine already has (user_id, watchable_type); appending watchable_id avoids
# a table lookup for each watcher row on MySQL/InnoDB.
class AddWatchersUserTypeWatchableIndex < ActiveRecord::Migration[6.1]
  def up
    columns = [:user_id, :watchable_type, :watchable_id]
    name = 'watchers_user_type_watchable'
    return if index_exists?(:watchers, columns, :name => name)

    add_index :watchers, columns, :name => name
  end

  def down
    remove_index :watchers, :name => 'watchers_user_type_watchable'
  end
end
