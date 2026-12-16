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

require 'issue'

# including IssueQuery needs the DB to be connected, which may not be the case when 'rails db:create'
begin
  require 'issue_query'
rescue
  return
end


module ExtendedWatchersIssuePatch
  # Project module that grants access to issues. Used to make sure that
  # watching never discloses issues when the module is disabled.
  def self.view_issues_project_module
    permission = Redmine::AccessControl.permission(:view_issues)
    permission && permission.project_module ? permission.project_module.to_s : 'issue_tracking'
  end

  module ExtendedWatchersIssueClassPatch
  
    def visible_condition(user, options={})
      return super(user, options) if (Setting.plugin_redmine_extended_watchers["policy"] == "default")
        
      watched_issues = []
  
      prj_clause = options.nil? || options[:project].nil? ? "1=1" : " #{Project.table_name}.id = #{options[:project].id} AND #{Project.table_name}.status != #{Project::STATUS_ARCHIVED}"
      prj_clause << " OR (#{Project.table_name}.lft > #{options[:project].lft} AND #{Project.table_name}.rgt < #{options[:project].rgt} AND #{Project.table_name}.status != #{Project::STATUS_ARCHIVED})" if !options.nil? and !options[:project].nil? and options[:with_subprojects]

      # Watching must not disclose issues of a project that is not active or
      # that does not have the issues module enabled. Without this guard the
      # OR branch used to bypass the project state/module checks done by
      # Project.allowed_to_condition on the core branch.
      module_name = ExtendedWatchersIssuePatch.view_issues_project_module
      project_guard =
        "#{Project.table_name}.status NOT IN (#{Project::STATUS_ARCHIVED}, #{Project::STATUS_SCHEDULED_FOR_DELETION})" \
        " AND EXISTS (SELECT 1 AS one FROM #{EnabledModule.table_name} em_watch" \
        " WHERE em_watch.project_id = #{Project.table_name}.id AND em_watch.name='#{module_name}')"
      prj_clause = "(#{project_guard}) AND (#{prj_clause})"
      prj_clause = "(" + Project.allowed_to_condition(user, :view_issues) + ") AND (" + prj_clause + ")" if user.id and user.logged? and Setting.plugin_redmine_extended_watchers["policy"] == "protected"

      # NOTE: Issue from is aliased to 'subtasks' to cope with IssueQuery's :total_estimated_hours QueryColumn

      # Drive the IN list from the watchers table of the current user. The old
      # form used "SELECT issues.id FROM issues INNER JOIN watchers ...", which
      # made MySQL materialize a join over the whole issues table inside an OR.
      # The result is the same set of issue ids, but the subquery is now bounded
      # by the number of issues watched by the user (and their groups).

      # Watcher subquery: issues watched by the user (or their groups) that pass
      # the project/module checks. The issues table is aliased as "realissue" so
      # that, in IssueQuery, the gsub that rewrites "issues" into "subtasks"
      # can be undone for this branch only (see available_columns override).

      watched_subquery = nil
      if user.id && user.logged? && !user.locked?
        user_ids = ([user.id] + user.groups.map(&:id).compact).join(',')

        # Project/module checks are applied to the alias "p" (projects) instead
        # of the real table name, mirroring Project.allowed_to_condition's own
        # rewriting when it is embedded in a subquery.
        prj_clause_p = prj_clause.gsub(/\b#{Project.table_name}\b/, 'p')

        watched_subquery =
          "SELECT #{Watcher.table_name}.watchable_id " \
          "FROM #{Watcher.table_name} " \
          "JOIN #{Issue.table_name} realissue ON realissue.id = #{Watcher.table_name}.watchable_id " \
          "JOIN #{Project.table_name} p ON p.id = realissue.project_id " \
          "WHERE #{Watcher.table_name}.watchable_type = 'Issue' " \
          "AND #{Watcher.table_name}.user_id IN (#{user_ids}) " \
          "AND ( #{prj_clause_p} )"
      end

      # Alias the joined projects table as "prj" (not "projects") so that SQLite
      # does not confuse it with the outer "projects" table in scopes such as
      # TimeEntry.left_join_issue, where "projects" is aliased differently.
      core_condition = super(user, options).gsub(/\b#{Project.table_name}\b/, 'prj')
      core_subquery =
        "SELECT #{Issue.table_name}.id FROM #{Issue.table_name} " \
        "JOIN #{Project.table_name} prj ON prj.id = #{Issue.table_name}.project_id " \
        "WHERE (#{core_condition})"

      if watched_subquery
        # prj_clause is applied inside the watcher subquery only (see
        # watched_subquery above): applying it at this level too would reference
        # the "projects" table in scopes where it is not available (e.g. the
        # LEFT OUTER JOIN in TimeEntry.left_join_issue), breaking the query.
        "( #{Issue.table_name}.id IN ( #{core_subquery} UNION #{watched_subquery} ) )"
      else
        "( #{super(user, options)} )"
      end
    end
    
    # patch act_as_activity_provider
    # postpone :limit option management in case the database can't handle IN+LIMIT into inner query for watchers
    def find_events(event_type, user, from, to, options)
      begin
        super(event_type, user, from, to, options)
      rescue
        provider_options = activity_provider_options[event_type]
        raise "#{self.name} can not provide #{event_type} events." if provider_options.nil?
        
        scope = provider_options[:scope]
        if !scope
          scope = self
        elsif scope.respond_to?(:call)
          scope = scope.call
        else
          ActiveSupport::Deprecation.warn "acts_as_activity_provider with implicit :scope option is deprecated. Please pass a scope on the #{self.name} as a proc."
        end
        
        if from && to
          scope = scope.where("#{provider_options[:timestamp]} BETWEEN ? AND ?", from, to)
        end
        
        if options[:author]
          return [] if provider_options[:author_key].nil?
          scope = scope.where("#{provider_options[:author_key]} = ?", options[:author].id)
        end
        
        if provider_options.has_key?(:permission)
          scope = scope.where(Project.allowed_to_condition(user, provider_options[:permission] || :view_project, options))
        elsif respond_to?(:visible)
          scope = scope.visible(user, options)
        else
          ActiveSupport::Deprecation.warn "acts_as_activity_provider with implicit :permission option is deprecated. Add a visible scope to the #{self.name} model or use explicit :permission option."
          scope = scope.where(Project.allowed_to_condition(user, "view_#{self.name.underscore.pluralize}".to_sym, options))
        end
        
        if options[:limit]
          # id and creation time should be in same order in most cases
          scope = scope.reorder("#{table_name}.id DESC").limit(options[:limit])
        end
  
        scope.to_a
      end
    end
    
    # Override the acts_as_watchable scope to report watchers through watchers groups
    def watched_by(user)
      if (user.is_a?(User))
        joins(:watcher_users).where("#{Watcher.table_name}.user_id IN (?)", user.groups.ids << user.id)
      else
        super(user)
      end
    end
    
  end
  
  
  module ExtendedWatchersIssueInstancePatch
    
    # Mirror of the SQL watcher clause: watching discloses an issue only while
    # the project is usable, the issues module is enabled and the user is active.
    def watcher_visibility_granted?(user)
      return false if user.nil? || !user.logged? || user.locked?
      # Issues being imported/created may not have a project yet, and
      # Issue#visible? is called by safe_attributes in that phase.
      return false if self.project.nil?
      return false if self.project.archived? || self.project.scheduled_for_deletion?
      return false unless self.project.enabled_modules.any? {|m| m.name == ExtendedWatchersIssuePatch.view_issues_project_module}
      self.indirect_watcher_users.include?(user)
    end

    def visible?(usr=nil)
      return true if Setting.plugin_redmine_extended_watchers["policy"] == "extended" && watcher_visibility_granted?(usr || User.current)
      
      (usr || User.current).allowed_to?(:view_issues, self.project, {issue: true}) do |role, user|
        visible = if user.logged?
          case role.issues_visibility
          when 'all'
            true
          when 'default'
            !self.is_private? || (self.author == user || user.is_or_belongs_to?(assigned_to))
          when 'own'
            self.author == user || user.is_or_belongs_to?(assigned_to)
          else
            false
          end
        else
          !self.is_private?
        end
        unless role.permissions_all_trackers?(:view_issues)
          visible &&= role.permissions_tracker_ids?(:view_issues, tracker_id)
        end
        visible ||= (Setting.plugin_redmine_extended_watchers["policy"] == "protected" && self.indirect_watcher_users.include?(usr || User.current))
        visible
      end
    end
    
    # true if user can be added as a watcher
    # in extended mode, any user is candidate since watching discloses visibility
    def valid_watcher?(user)
      return true if Setting.plugin_redmine_extended_watchers["policy"] == "extended"
      
      return true unless respond_to?(:visible?)
      return true unless user.is_a?(User)
      
      return visible?(user) if Setting.plugin_redmine_extended_watchers["policy"] == "default"
      
      user.allowed_to?(:view_issues, self.project)
    end
    
    def watched_by?(user)
      if (user && user.is_a?(User))
        !!(self.watcher_user_ids.detect {|uid| (user.groups.ids << user.id).include? uid })
      else
        super(user)
      end
    end
  
    # Extend the acts_as_watchable scope to report watchers through watchers groups
    def indirect_watcher_users
      users = watcher_users.load
    
      users.flat_map do |user|
        if user.is_a?(Group)
          User.in_group(user)
        else
          [user]
        end
      end.uniq
    end

  end
  
  
  module ExtendedWatchersIssueQueryClassPatch
    
    # IssueQuery replaces 'issues' with 'subtasks' over visible_condition string, to calculate the estimated hours recursively,
    # thus additional statements are compromised.
    # Here extending the substitution to achieve a "FROM issues subtasks" instead of "FROM subtasks" (which does not exist)

    def available_columns
      columns = super
      index = columns.find_index { |column| column.name == :total_estimated_hours }

      if index
        columns[index] = QueryColumn.new(
          :total_estimated_hours,
          sortable: lambda {
            condition = Issue.visible_condition(User.current)

            # Rewrite every "issues" to "subtasks" first; then restore the
            # watcher branch's table name (aliased as "realissue") and fix the
            # FROM clause of the (now unmarked) core branch.
            condition = condition.gsub(/\bissues\b/, 'subtasks')
            condition = condition.gsub(/subtasks realissue/, 'issues realissue')
            condition = condition.gsub(/FROM +(\"|\`|\')?subtasks[^ ]?/, "FROM #{Issue.table_name} subtasks")
            "COALESCE((SELECT SUM(estimated_hours) FROM #{Issue.table_name} subtasks" \
            " WHERE #{condition}" \
            "       AND subtasks.root_id = #{Issue.table_name}.root_id AND subtasks.lft >= #{Issue.table_name}.lft AND subtasks.rgt <= #{Issue.table_name}.rgt), 0)"
          },
          default_order: 'desc'
        )
      end

      columns
    end
    
  end
end



unless Issue.included_modules.include?(ExtendedWatchersIssuePatch::ExtendedWatchersIssueInstancePatch)
    Issue.prepend(ExtendedWatchersIssuePatch::ExtendedWatchersIssueInstancePatch)
end

unless Issue.singleton_class.included_modules.include?(ExtendedWatchersIssuePatch::ExtendedWatchersIssueClassPatch)
  Issue.singleton_class.prepend(ExtendedWatchersIssuePatch::ExtendedWatchersIssueClassPatch)
end

unless IssueQuery.singleton_class.included_modules.include?(ExtendedWatchersIssuePatch::ExtendedWatchersIssueQueryClassPatch)
  IssueQuery.singleton_class.prepend(ExtendedWatchersIssuePatch::ExtendedWatchersIssueQueryClassPatch)
end

