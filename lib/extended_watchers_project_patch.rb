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

  # Request-scoped cache of project ids per module. Reset at the end of each
  # request by ActionDispatch::Executor, so a module's project set is queried
  # at most once per request.
  class ExtendedWatchersCurrent < ActiveSupport::CurrentAttributes
    attribute :module_project_ids
  end

  def self.cached_project_ids_for_module(module_name)
    cache = ExtendedWatchersCurrent.module_project_ids ||= {}
    cache[module_name] ||= EnabledModule.where(:name => module_name).distinct.pluck(:project_id)
  end

  # Build the module-enabled check as a literal IN list instead of letting the
  # core emit a correlated EXISTS. MySQL cannot decorrelate that EXISTS into a
  # semi-join when the condition is combined with an OR (the watcher clause),
  # and ends up re-running it for every issue row.
  def self.module_project_ids_condition(module_name)
    ids = cached_project_ids_for_module(module_name)
    "#{Project.table_name}.id IN (#{ids.empty? ? 'NULL' : ids.join(',')})"
  rescue ActiveRecord::ActiveRecordError
    # DB not available yet (e.g. db:create): fall back to the core EXISTS.
    nil
  end

   def allowed_to_condition(user, permission, options={})
     skip_pre_condition = options[:skip_pre_condition]

     # Ask the core to skip its own module pre-condition and inject an equivalent
     # literal IN list at the front, so the condition stays a flat conjunction.
     # Only :view_issues is affected: it is the permission whose EXISTS gets
     # entangled in the watcher OR inside Issue.visible_condition.
     perm = Redmine::AccessControl.permission(permission)
     module_condition =
       if permission == :view_issues && perm && perm.project_module && !skip_pre_condition
         ExtendedWatchersProjectPatch.module_project_ids_condition(perm.project_module.to_s)
       end

     if module_condition
       condition = super(user, permission, options.merge(:skip_pre_condition => true))
       condition = "#{module_condition} AND (#{condition})"
     else
       condition = super(user, permission, options)
     end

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
