# Redmine - project management software
# Copyright (C) 2006-2017  Jean-Philippe Lang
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

require_relative '../test_helper'

# Contract tests for Issue.visible_condition as overridden by redmine_extended_watchers.
#
# They cover what the visibility matrix in issue_test.rb does not:
#   * :project / :with_subprojects scoping (no leak from other project subtrees)
#   * group watchers and duplicate watcher rows
#   * string-embedding callers (IssueQuery sorting, custom field filters,
#     Journal.visible, Issue.load_visible_relations)
#   * TimeEntry.visible not inheriting watcher visibility, anonymous users
#   * hidden projects (archived, scheduled for deletion, disabled module)
#     and locked users must not be disclosed by watching
class VisibleConditionContractTest < ActiveSupport::TestCase
  fixtures :projects, :users, :email_addresses, :user_preferences, :members, :member_roles, :roles,
           :groups_users, :trackers, :projects_trackers, :enabled_modules, :versions,
           :issue_statuses, :issue_categories, :issue_relations, :workflows, :enumerations,
           :issues, :journals, :journal_details, :watchers,
           :custom_fields, :custom_fields_projects, :custom_fields_trackers, :custom_values,
           :time_entries

  include Redmine::I18n

  def setup
    set_language_if_valid 'en'
    # Non member user: no role grants view_issues on any project.
    @user = User.find(9)
    assert @user.projects.empty?
  end

  def teardown
    User.current = nil
  end

  def with_policy(policy)
    with_settings :plugin_redmine_extended_watchers => { 'policy' => policy } do
      yield
    end
  end

  def watch(issue, user=@user)
    Watcher.create!(:watchable => issue, :user => user)
    issue.reload
  end

  def test_watched_issues_respect_project_and_subproject_scope
    parent = Project.generate!(:is_public => true, :name => 'contract-parent')
    subproject = Project.generate_with_parent!(parent, :is_public => true, :name => 'contract-sub')
    unrelated = Project.generate!(:is_public => true, :name => 'contract-unrelated')
    in_subproject = Issue.generate!(:project => subproject, :is_private => true)
    in_unrelated = Issue.generate!(:project => unrelated, :is_private => true)
    [in_subproject, in_unrelated].each {|issue| watch(issue) }

    with_policy('extended') do
      visible = Issue.visible(@user, :project => parent).where(:id => [in_subproject.id, in_unrelated.id]).pluck(:id)
      assert_not_include in_subproject.id, visible
      assert_not_include in_unrelated.id, visible

      visible = Issue.visible(@user, :project => parent, :with_subprojects => true).
                  where(:id => [in_subproject.id, in_unrelated.id]).pluck(:id)
      assert_include in_subproject.id, visible
      assert_not_include in_unrelated.id, visible, 'a watched issue must not leak from another project subtree'
    end
  end

  def test_group_watcher_and_duplicate_watcher_rows_do_not_duplicate_issues
    user = User.find(8)
    group = user.groups.first
    assert_not_nil group
    project = Project.generate!(:is_public => false, :name => 'contract-groups')
    issue = Issue.generate!(:project => project, :is_private => true)
    watch(issue, user)
    watch(issue, group)

    with_policy('extended') do
      scope = Issue.visible(user).where(:id => issue.id)
      assert_equal 1, scope.count
      assert_equal 1, scope.to_a.size
      assert issue.reload.visible?(user)
    end
  end

  def test_issue_query_total_estimated_hours_uses_visible_condition
    # Public project: the non member sees the parent through the non member
    # role, but only the watched private child is disclosed by the plugin.
    project = Project.generate!(:is_public => true, :name => 'contract-estimated')
    parent = Issue.generate!(:project => project, :estimated_hours => 1.0, :is_private => false)
    child = Issue.generate!(:project => project, :estimated_hours => 10.0,
                            :is_private => true, :parent_issue_id => parent.id)
    watch(child)
    other = Issue.generate!(:project => Project.find(1), :estimated_hours => 5.0)

    %w[default protected extended].each do |policy|
      with_policy(policy) do
        with_current_user(@user) do
          query = IssueQuery.new(:name => '_', :sort_criteria => [['total_estimated_hours', 'asc']])
          ids = query.issue_ids # must not raise: the gsub on visible_condition must produce valid SQL
          assert_include parent.id, ids
          assert_include other.id, ids
          assert_equal Issue.visible(@user).where(:id => child.id).exists?, ids.include?(child.id)
          # The watched child's hours change the parent's total ordering.
          if policy == 'default'
            assert ids.index(parent.id) < ids.index(other.id), 'hidden child hours must not be counted'
          else
            assert ids.index(other.id) < ids.index(parent.id), 'watched child hours must be counted'
          end
        end
      end
    end
  end

  def test_issue_custom_field_filter_includes_watched_issue
    project = Project.generate!(:is_public => false, :name => 'contract-cf')
    issue = Issue.generate!(:project => project, :is_private => true)
    watch(issue)
    CustomValue.create!(:custom_field => IssueCustomField.find(1), :customized => issue, :value => 'MySQL')

    %w[default protected extended].each do |policy|
      with_policy(policy) do
        with_current_user(@user) do
          query = IssueQuery.new(:name => '_',
                                 :filters => {'cf_1' => {:operator => '=', :values => ['MySQL']}})
          ids = query.issue_ids
          assert_equal policy == 'extended', ids.include?(issue.id),
                       "custom field filter must #{policy == 'extended' ? '' : 'not '}see the watched issue in #{policy}"
        end
      end
    end
  end

  def test_journal_visible_includes_notes_of_watched_issue
    project = Project.generate!(:is_public => false, :name => 'contract-journal')
    issue = Issue.generate!(:project => project, :is_private => true)
    watch(issue)
    journal = issue.journals.create!(:user => User.find(2), :notes => 'watched note')

    with_policy('default') { assert_not Journal.visible(@user).where(:id => journal.id).exists? }
    with_policy('protected') { assert_not Journal.visible(@user).where(:id => journal.id).exists? }
    with_policy('extended') { assert Journal.visible(@user).where(:id => journal.id).exists? }
  end

  def test_time_entry_visible_does_not_inherit_watcher_visibility
    project = Project.generate!(:is_public => false, :name => 'contract-time')
    issue = Issue.generate!(:project => project, :is_private => true)
    watch(issue)
    author = User.find(2)
    entry = TimeEntry.generate!(:issue => issue, :user => author, :author => author,
                                :hours => 1.0, :activity => TimeEntryActivity.first)

    %w[default protected extended].each do |policy|
      with_policy(policy) do
        assert_not TimeEntry.visible(@user).where(:id => entry.id).exists?,
                   'watching an issue must not grant view_time_entries'
      end
    end
  end

  def test_load_visible_relations_with_watched_issues
    project = Project.generate!(:is_public => false, :name => 'contract-relations')
    issue = Issue.generate!(:project => project, :is_private => true)
    related = Issue.generate!(:project => project, :is_private => true)
    [issue, related].each {|i| watch(i) }
    relation = IssueRelation.create!(:issue_from => issue, :issue_to => related, :relation_type => 'relates')

    with_policy('default') do
      Issue.load_visible_relations([issue.reload], @user)
      assert_empty issue.instance_variable_get(:@relations).to_a
    end
    with_policy('extended') do
      Issue.load_visible_relations([issue.reload], @user)
      assert_include relation.id, issue.instance_variable_get(:@relations).map(&:id)
    end
  end

  def test_anonymous_user_never_gets_watched_visibility
    project = Project.generate!(:is_public => false, :name => 'contract-anonymous')
    issue = Issue.generate!(:project => project, :is_private => true)
    watch(issue) # watched by a logged user, not by the anonymous one

    %w[default protected extended].each do |policy|
      with_policy(policy) do
        assert_not Issue.visible(User.anonymous).where(:id => issue.id).exists?
      end
    end
  end

  # Watching must not disclose issues of a hidden project (archived or
  # scheduled for deletion) or of a project without the issues module.
  def test_extended_mode_does_not_disclose_watched_issues_in_hidden_projects
    [
      ['archived', Project::STATUS_ARCHIVED],
      ['scheduled for deletion', Project::STATUS_SCHEDULED_FOR_DELETION]
    ].each do |label, status|
      project = Project.generate!(:is_public => false, :name => "contract-#{status}")
      issue = Issue.generate!(:project => project, :is_private => true)
      watch(issue)
      project.update_column(:status, status)

      with_policy('extended') do
        assert_not Issue.visible(@user).where(:id => issue.id).exists?, "#{label}: SQL scope"
        assert_not issue.reload.visible?(@user), "#{label}: instance"
        assert_not @user.allowed_to?(:view_issues, project), "#{label}: allowed_to?"
        assert_not Project.visible(@user).where(:id => project.id).exists?
      end
      with_policy('protected') do
        assert_not Issue.visible(@user).where(:id => issue.id).exists?
      end
    end

    project = Project.generate!(:is_public => false, :name => 'contract-no-module')
    issue = Issue.generate!(:project => project, :is_private => true)
    watch(issue)
    project.enabled_modules.where(:name => 'issue_tracking').delete_all
    project.reload

    with_policy('extended') do
      assert_not Issue.visible(@user).where(:id => issue.id).exists?
      assert_not issue.reload.visible?(@user)
      assert_not @user.allowed_to?(:view_issues, project)
    end
    with_policy('protected') do
      assert_not Issue.visible(@user).where(:id => issue.id).exists?
    end
  end

  # User#logged? is true for locked users, so the plugin must guard explicitly
  # instead of relying on the standard logged? check.
  def test_locked_user_does_not_get_watched_visibility_in_extended_mode
    project = Project.generate!(:is_public => false, :name => 'contract-locked')
    issue = Issue.generate!(:project => project, :is_private => true)
    watch(issue)
    @user.update_column(:status, User::STATUS_LOCKED)
    @user.reload

    with_policy('extended') do
      assert @user.logged?
      assert_not Issue.visible(@user).where(:id => issue.id).exists?
      assert_not issue.reload.visible?(@user)
      assert_not @user.allowed_to?(:view_issues, project)
    end
    with_policy('protected') do
      assert_not Issue.visible(@user).where(:id => issue.id).exists?
    end
  end
end
