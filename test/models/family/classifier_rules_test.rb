require "test_helper"

class Family::ClassifierRulesTest < ActiveSupport::TestCase
  include EntriesTestHelper
  include ActiveJob::TestHelper

  setup do
    @family = Family.create!(name: "Classifier rules family", seed_default_categories: false)
    @account = @family.accounts.create!(name: "Rules test", balance: 100, currency: "USD", accountable: Depository.new)
    @coffee = @family.categories.create!(name: "Coffee")
    @groceries = @family.categories.create!(name: "Groceries")
    @tag = @family.tags.create!(name: "Review")
  end

  test "a new family gets the matcher, Bayes and AI categorization on, and AI merchant detection off" do
    rules = @family.rules.ordered.includes(:actions)

    assert_equal [
      [ "Merchant matcher", 1, true, "fill_similar_merchants" ],
      [ "Category classifier", 2, true, "bayes_categorize" ],
      [ "AI merchant detection", 3, false, "auto_detect_merchants" ],
      [ "AI categorization", 4, true, "auto_categorize" ]
    ], rules.map { |rule| [ rule.name, rule.position, rule.active?, rule.actions.sole.action_type ] }
    assert rules.all? { |rule| rule.conditions.none? }
  end

  test "a new family is seeded with the default categories, in its own locale" do
    family = Family.create!(name: "Seeded family", locale: "fr")

    expected = I18n.with_locale("fr") { I18n.t("models.category.defaults.groceries") }
    assert_includes family.categories.pluck(:name), expected
    assert_operator family.categories.count, :>=, 15
  end

  test "seeding can be skipped for a family that builds its own categories" do
    assert_equal 2, @family.categories.count
  end

  test "an AI rule's switch is whether its rule is on" do
    assert @family.classifier_rule_active?("auto_categorize")

    @family.set_classifier_rule_active!("auto_categorize", false)

    assert_not @family.classifier_rule_active?("auto_categorize")
    assert_not @family.classifier_rule_active?("auto_detect_merchants")
  end

  test "an AI rule that's off sends nothing to the AI" do
    uncategorized("Starbucks Coffee")
    @family.set_classifier_rule_active!("auto_categorize", false)

    assert_no_enqueued_jobs(only: Ai::GenerationJob) do
      ApplyRulesJob.perform_now(@family)
    end
  end

  test "an AI rule that's on queues the AI after the free steps" do
    use_ai_routes
    # An admin who turned AI on: categorizing needs the family's consent.
    @family.users.create!(email: "rules-admin@example.com", password: "password123!A", first_name: "Rules", last_name: "Admin",
                          role: "admin", ai_enabled: true)
    uncategorized("Starbucks Coffee")

    assert_enqueued_jobs 1, only: Ai::GenerationJob do
      ApplyRulesJob.perform_now(@family)
    end
    run = Ai::GenerationRun.find(enqueued_jobs.last["arguments"].second["run_id"])
    assert_equal "categorize", run.feature.to_s
  end

  test "an added rule goes in at the top, the others moving down" do
    mine = name_rule("Mine", "Starbucks", tags: [ @tag ])
    @family.classifier_rules("bayes_categorize").destroy_all
    @family.classifier_rules("fill_similar_merchants").destroy_all

    @family.add_classifier_rule!("bayes_categorize")
    @family.add_classifier_rule!("fill_similar_merchants")
    @family.classifier_rules("bayes_categorize").destroy_all
    @family.add_classifier_rule!("bayes_categorize")

    # A deleted rule leaves a gap in the numbers, as any does; the order holds.
    assert_equal [ "Category classifier", "Merchant matcher", "AI merchant detection", "AI categorization", "Mine" ],
                 @family.rules.ordered.map(&:name)
    assert_equal [ 1, 2 ], @family.rules.ordered.first(2).map(&:position)
    assert_operator mine.reload.position, :>, 4
  end

  test "an added rule moves rule groups down with the rules" do
    loose = name_rule("Loose", "Starbucks", tags: [ @tag ])
    group = @family.rule_groups.create!(name: "Groceries")
    grouped = name_rule("Grouped", "Safeway", tags: [ @tag ])
    grouped.update!(rule_group: group)
    @family.classifier_rules("bayes_categorize").destroy_all

    @family.add_classifier_rule!("bayes_categorize")

    items = Rule::Layout.new(@family).items
    assert_equal [ "Category classifier", "Merchant matcher", "AI merchant detection", "AI categorization", "Loose", "group:Groceries" ],
                 items.map { |item| item.group? ? "group:#{item.group.name}" : item.rule.name }
    assert_equal [ grouped ], items.last.rules
    assert_equal [ "Category classifier", "Merchant matcher", "AI merchant detection", "AI categorization", "Loose", "Grouped" ],
                 @family.rules.ordered.map(&:name)
  end

  test "the switch is whether the rule is on" do
    @family.set_classifier_rule_active!("bayes_categorize", false)

    assert_not @family.classifier_rule_active?("bayes_categorize")
    assert @family.classifier_rule_active?("fill_similar_merchants")
    @family.classifier_rules("bayes_categorize").destroy_all
    assert_not @family.classifier_rule_active?("bayes_categorize")
  end

  test "Bayes categorizes in the rule run, and a rule below it can still change its pick" do
    train_two_categories
    picked = uncategorized("Starbucks Coffee")
    corrected = uncategorized("Starbucks Coffee beans")
    name_rule("Beans", "beans", category: @groceries)

    ApplyRulesJob.perform_now(@family)

    assert_equal @coffee, picked.reload.category
    assert_equal "bayes", picked.data_enrichments.find_by(attribute_name: "category_id").source
    assert_equal @groceries, corrected.reload.category
  end

  test "a rule moved above Bayes that stops processing keeps Bayes off its transactions" do
    train_two_categories
    held = uncategorized("Starbucks Coffee")
    exception = name_rule("Hold for review", "Starbucks", tags: [ @tag ], stop_processing: true)
    Rule::Layout.new(@family).reorder!([ "rule:#{exception.id}" ] + (@family.rules.ordered.ids - [ exception.id ]).map { |id| "rule:#{id}" })

    ApplyRulesJob.perform_now(@family)

    assert_nil held.reload.category
    assert_includes held.tags, @tag
  end

  test "applying a rule below them runs the matcher and Bayes first" do
    train_two_categories
    transaction = uncategorized("Starbucks Coffee")
    tagging = name_rule("Tag coffee", "Starbucks", tags: [ @tag ])

    RuleJob.perform_now(tagging)

    assert_equal @coffee, transaction.reload.category
    assert_includes transaction.tags, @tag
  end

  private
    # 10 coffee + 10 groceries, so the Bayes training guard passes (as in
    # AutoCategorizeTransactionsTest).
    def train_two_categories
      10.times { create_transaction(account: @account, name: "Starbucks Coffee", category: @coffee) }
      10.times { create_transaction(account: @account, name: "Safeway Groceries", category: @groceries) }
    end

    def uncategorized(name)
      create_transaction(account: @account, name: name).transaction
    end

    def name_rule(name, match, category: nil, tags: nil, stop_processing: false)
      actions = []
      actions << Rule::Action.new(action_type: "set_transaction_category", value: category.id) if category
      actions << Rule::Action.new(action_type: "set_transaction_tags", value: tags.map(&:id)) if tags
      @family.rules.create!(name: name, resource_type: "transaction", active: true, stop_processing: stop_processing,
                            conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: match) ],
                            actions: actions)
    end
end
