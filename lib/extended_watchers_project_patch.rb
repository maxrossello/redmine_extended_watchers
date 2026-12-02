# Extended Watchers plugin for Redmine
# Copyright (C) 2013-  Massimo Rossello
#
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License
# as published by the Free Software Foundation; either version 3
# of the License, or (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program; if not, write to the Free Software
# Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301, USA.

require_dependency 'user'

module ExtendedWatchersProjectPatch

   def allowed_to_condition(user, permission, options={})
     condition = super(user, permission, options)
     return condition if (permission != :view_project or (setting = Setting.plugin_redmine_extended_watchers["policy"]) == "default")
     
     # Drive the subquery from the watcher rows of the current user instead of
     # joining projects with the whole issues table and evaluating the complete
     # issue visibility condition for every issue. With a large issues table the
     # latter is materialized by MySQL as a huge intermediate result.
     user_ids = [user.id] + user.groups.map(&:id).compact
     watched_projects =
       Watcher.joins("INNER JOIN #{Issue.table_name} i ON i.id = #{Watcher.table_name}.watchable_id")
              .joins("INNER JOIN #{Project.table_name} p ON p.id = i.project_id")
              .where(:watchable_type => Issue.base_class.name, :user_id => user_ids)
              .where("p.status <> ? AND p.status <> ?", Project::STATUS_ARCHIVED, Project::STATUS_SCHEDULED_FOR_DELETION)
              .where("EXISTS (SELECT 1 FROM #{EnabledModule.table_name} em_watch" \
                     " WHERE em_watch.project_id = p.id AND em_watch.name = 'issue_tracking')")
              .select("DISTINCT p.id")

     if setting == "protected"
       # In protected mode watching grants visibility only inside projects where
       # the user already has the view_issues permission through a role.
       watched_projects = watched_projects.where(
         Project.allowed_to_condition(user, :view_issues).gsub(/\b#{Project.table_name}\b/, 'p')
       )
     end

     return "( " + condition + " OR (#{Project.table_name}.id IN (#{watched_projects.to_sql})) )"
   end
   
end

unless Project.singleton_class.included_modules.include?(ExtendedWatchersProjectPatch)
   Project.singleton_class.prepend(ExtendedWatchersProjectPatch)
end
