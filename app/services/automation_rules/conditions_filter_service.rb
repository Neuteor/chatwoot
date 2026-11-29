require 'json'

class AutomationRules::ConditionsFilterService < FilterService
  ATTRIBUTE_MODEL = 'contact_attribute'.freeze

  def initialize(rule, conversation = nil, options = {})
    super([], nil)
    # assign rule, conversation and account to instance variables
    @rule = rule
    @conversation = conversation
    @account = conversation.account

    # setup filters from json file
    file = File.read('./lib/filters/filter_keys.yml')
    @filters = YAML.safe_load(file)

    @conversation_filters = @filters['conversations']
    @contact_filters = @filters['contacts']
    @message_filters = @filters['messages']

    @options = options
    @changed_attributes = options[:changed_attributes]
  end

  # Captain is asked only when its answer can change the outcome. AND and OR never negate a condition,
  # so a rule that gives the same result with every Captain condition unmet and met gives that result
  # whatever Captain would answer.
  def perform
    return false unless rule_valid?
    return matches?({}) if captain_indexes.empty?

    unmet_result = matches?(captain_indexes.index_with(false))
    return unmet_result if unmet_result == matches?(captain_indexes.index_with(true))

    matches?(Captain::AutomationConditionService.new(
      conditions: @rule.conditions, conversation: @conversation, message: @options[:message]
    ).perform)
  rescue StandardError => e
    Rails.logger.error "Error in AutomationRules::ConditionsFilterService: #{e.message}"
    Rails.logger.info "AutomationRules::ConditionsFilterService failed while processing rule #{@rule.id} for conversation #{@conversation.id}"
    false
  end

  def rule_valid?
    is_valid = AutomationRules::ConditionValidationService.new(@rule).perform
    Rails.logger.info "Automation rule condition validation failed for rule id: #{@rule.id}" unless is_valid
    @rule.authorization_error! unless is_valid

    is_valid
  end

  def filter_operation(query_hash, current_index)
    if query_hash[:filter_operator] == 'starts_with'
      @filter_values["value_#{current_index}"] = "#{string_filter_values(query_hash)}%"
      like_filter_string(query_hash[:filter_operator], current_index)
    else
      super
    end
  end

  def apply_filter(query_hash, current_index)
    conversation_filter = @conversation_filters[query_hash['attribute_key']]
    contact_filter = @contact_filters[query_hash['attribute_key']]
    message_filter = @message_filters[query_hash['attribute_key']]

    if query_hash['attribute_key'] == Captain::AutomationConditionService::ATTRIBUTE_KEY
      @query_string += captain_query_string(query_hash, current_index)
    elsif conversation_filter
      @query_string += conversation_query_string('conversations', conversation_filter, query_hash.with_indifferent_access, current_index)
    elsif contact_filter
      @query_string += contact_query_string(contact_filter, query_hash.with_indifferent_access, current_index)
    elsif message_filter
      @query_string += message_query_string(message_filter, query_hash.with_indifferent_access, current_index)
    elsif custom_attribute(query_hash['attribute_key'], @account, query_hash['custom_attribute_type'])
      # send table name according to attribute key right now we are supporting contact based custom attribute filter
      @query_string += custom_attribute_query(query_hash.with_indifferent_access, query_hash['custom_attribute_type'], current_index)
    end
  end

  # If attribute_changed type filter is present perform this against array
  def perform_attribute_changed_filter(records)
    @attribute_changed_records = []
    current_attribute_changed_record = base_relation
    filter_based_on_attribute_change(records, current_attribute_changed_record)

    @attribute_changed_records.uniq
  end

  # Loop through attribute_changed_query_filter
  def filter_based_on_attribute_change(records, current_attribute_changed_record)
    @attribute_changed_query_filter.each do |filter|
      @changed_attributes = @changed_attributes.with_indifferent_access
      changed_attribute = @changed_attributes[filter['attribute_key']].presence

      if changed_attribute[0].in?(filter['values']['from']) && changed_attribute[1].in?(filter['values']['to'])
        @attribute_changed_records = attribute_changed_filter_query(filter, records, current_attribute_changed_record)
      end
      current_attribute_changed_record = @attribute_changed_records
    end
  end

  # We intersect with the record if query_operator-AND is present and union if query_operator-OR is present
  def attribute_changed_filter_query(filter, records, current_attribute_changed_record)
    if filter['query_operator'] == 'AND'
      @attribute_changed_records + (current_attribute_changed_record & records)
    else
      @attribute_changed_records + (current_attribute_changed_record | records)
    end
  end

  # Captain's answer is bound as a boolean so it takes part in the AND/OR chain like any SQL condition.
  def captain_query_string(query_hash, current_index)
    @filter_values["value_#{current_index}"] = @captain_answers[current_index]
    " :value_#{current_index} #{query_hash['query_operator']} "
  end

  def message_query_string(current_filter, query_hash, current_index)
    attribute_key = query_hash['attribute_key']
    query_operator = query_hash['query_operator']

    attribute_key = 'processed_message_content' if attribute_key == 'content'
    attribute_key = 'private' if attribute_key == 'private_note'

    filter_operator_value = filter_operation(query_hash, current_index)

    case current_filter['attribute_type']
    when 'standard'
      if current_filter['data_type'] == 'text'
        " LOWER(messages.#{attribute_key}) #{filter_operator_value} #{query_operator} "
      else
        " messages.#{attribute_key} #{filter_operator_value} #{query_operator} "
      end
    end
  end

  # This will be used in future for contact automation rule
  def contact_query_string(current_filter, query_hash, current_index)
    attribute_key = query_hash['attribute_key']
    query_operator = query_hash['query_operator']

    filter_operator_value = filter_operation(query_hash, current_index)

    case current_filter['attribute_type']
    when 'additional_attributes'
      " contacts.additional_attributes ->> '#{attribute_key}' #{filter_operator_value} #{query_operator} "
    when 'standard'
      " contacts.#{attribute_key} #{filter_operator_value} #{query_operator} "
    end
  end

  def conversation_query_string(table_name, current_filter, query_hash, current_index)
    attribute_key = query_hash['attribute_key']
    query_operator = query_hash['query_operator']

    if attribute_key == 'assignee_id' && query_hash['filter_operator'].in?(%w[is_present is_not_present])
      return assignee_presence_filter(table_name, query_hash)
    end

    return " #{tag_filter_query(query_hash, current_index)} " if attribute_key == 'labels'

    filter_operator_value = filter_operation(query_hash, current_index)

    case current_filter['attribute_type']
    when 'additional_attributes'
      " #{table_name}.additional_attributes ->> '#{attribute_key}' #{filter_operator_value} #{query_operator} "
    when 'standard'
      " #{table_name}.#{attribute_key} #{filter_operator_value} #{query_operator} "
    end
  end

  private

  def captain_indexes
    @captain_indexes ||= @rule.conditions.each_index.select do |index|
      @rule.conditions[index]['attribute_key'] == Captain::AutomationConditionService::ATTRIBUTE_KEY
    end
  end

  def matches?(captain_answers)
    @captain_answers = captain_answers

    if use_ruby_evaluation?
      return evaluate_conditions_in_ruby
    end

    @query_string = ''
    @filter_values = {}
    @attribute_changed_query_filter = []

    @rule.conditions.each_with_index do |query_hash, current_index|
      @attribute_changed_query_filter << query_hash and next if query_hash['filter_operator'] == 'attribute_changed'

      apply_filter(query_hash, current_index)
    end

    records = base_relation.where(@query_string, @filter_values.with_indifferent_access)
    records = perform_attribute_changed_filter(records) if @attribute_changed_query_filter.any?

    records.any?
  end

  def filter_config
    {
      entity: 'Conversation',
      table_name: 'conversations'
    }
  end

  def use_ruby_evaluation?
    @rule.conditions.any? do |cond|
      %w[greater_than less_than].include?(cond['filter_operator']) || numeric_attribute?(cond)
    end
  end

  def numeric_attribute?(query_hash)
    attribute_key = query_hash['attribute_key']
    conversation_filter = @conversation_filters[attribute_key]
    contact_filter = @contact_filters[attribute_key]
    message_filter = @message_filters[attribute_key]

    filter = conversation_filter || contact_filter || message_filter
    if filter
      %w[number integer decimal].include?(filter['data_type'])
    else
      custom_attribute_type = query_hash['custom_attribute_type'].presence || 'contact_attribute'
      definition = @account.custom_attribute_definitions.where(
        attribute_model: custom_attribute_type
      ).find_by(attribute_key: attribute_key)
      definition&.attribute_display_type == 'number'
    end
  end

  def evaluate_conditions_in_ruby
    return true if @rule.conditions.blank?

    result = nil
    next_operator = nil

    @rule.conditions.each_with_index do |condition, index|
      cond_with_index = condition.merge('current_index' => index)
      cond_result = evaluate_condition_in_ruby(cond_with_index)

      if result.nil?
        result = cond_result
      else
        if next_operator == 'OR'
          result = result || cond_result
        else
          result = result && cond_result
        end
      end

      next_operator = condition['query_operator']&.upcase
    end

    result
  end

  def evaluate_condition_in_ruby(query_hash)
    attribute_key = query_hash['attribute_key']
    filter_operator = query_hash['filter_operator']
    values = query_hash['values'] || []

    if attribute_key == Captain::AutomationConditionService::ATTRIBUTE_KEY
      return @captain_answers[query_hash['current_index'] || 0] || false
    end

    if filter_operator == 'attribute_changed'
      return false if @changed_attributes.blank?
      changed_attr = @changed_attributes.with_indifferent_access[attribute_key].presence
      return false if changed_attr.blank?
      from_values = query_hash['values']&.[]('from') || []
      to_values = query_hash['values']&.[]('to') || []
      return from_values.include?(changed_attr[0]) && to_values.include?(changed_attr[1])
    end

    if attribute_key == 'labels'
      label_list = @conversation.label_list
      case filter_operator
      when 'equal_to'
        return (values & label_list).any?
      when 'not_equal_to'
        return (values & label_list).empty?
      when 'is_present'
        return label_list.any?
      when 'is_not_present'
        return label_list.empty?
      else
        return false
      end
    end

    if attribute_key == 'assignee_id' && %w[is_present is_not_present].include?(filter_operator)
      has_assignee = @conversation.assignee_id.present? || @conversation.ai_assignee_id.present?
      return filter_operator == 'is_present' ? has_assignee : !has_assignee
    end

    raw_value = get_attribute_value(query_hash)

    if %w[greater_than less_than].include?(filter_operator)
      return false if raw_value.nil?
      attr_val = Float(raw_value) rescue nil
      return false if attr_val.nil?
      threshold_val = Float(values.first) rescue nil
      return false if threshold_val.nil?

      case filter_operator
      when 'greater_than'
        return attr_val > threshold_val
      when 'less_than'
        return attr_val < threshold_val
      end
    end

    case filter_operator
    when 'equal_to'
      if raw_value.nil?
        return values.include?(nil) || values.include?('')
      end
      if values.first.present?
        attr_val = Float(raw_value) rescue nil
        threshold_val = Float(values.first) rescue nil
        if !attr_val.nil? && !threshold_val.nil?
          return attr_val == threshold_val
        end
      end
      if raw_value.is_a?(TrueClass) || raw_value.is_a?(FalseClass)
        val = values.first
        val = (val == 'true' || val == true) if val.is_a?(String) || val.is_a?(TrueClass) || val.is_a?(FalseClass)
        return raw_value == val
      end
      return values.map(&:to_s).include?(raw_value.to_s)
    when 'not_equal_to'
      if raw_value.nil?
        return !values.include?(nil) && !values.include?('')
      end
      if values.first.present?
        attr_val = Float(raw_value) rescue nil
        threshold_val = Float(values.first) rescue nil
        if !attr_val.nil? && !threshold_val.nil?
          return attr_val != threshold_val
        end
      end
      if raw_value.is_a?(TrueClass) || raw_value.is_a?(FalseClass)
        val = values.first
        val = (val == 'true' || val == true) if val.is_a?(String) || val.is_a?(TrueClass) || val.is_a?(FalseClass)
        return raw_value != val
      end
      return !values.map(&:to_s).include?(raw_value.to_s)
    when 'contains'
      return false if raw_value.blank?
      return values.any? { |v| raw_value.to_s.downcase.include?(v.to_s.downcase) }
    when 'does_not_contain'
      return true if raw_value.blank?
      return values.none? { |v| raw_value.to_s.downcase.include?(v.to_s.downcase) }
    when 'starts_with'
      return false if raw_value.blank?
      return values.any? { |v| raw_value.to_s.downcase.start_with?(v.to_s.downcase) }
    when 'is_present'
      return raw_value.present?
    when 'is_not_present'
      return raw_value.blank?
    else
      false
    end
  rescue StandardError => e
    Rails.logger.error "Error in evaluate_condition_in_ruby: #{e.message}"
    false
  end

  def get_attribute_value(query_hash)
    attribute_key = query_hash['attribute_key']
    conversation_filter = @conversation_filters[attribute_key]
    contact_filter = @contact_filters[attribute_key]
    message_filter = @message_filters[attribute_key]

    if conversation_filter
      if conversation_filter['attribute_type'] == 'additional_attributes'
        @conversation.additional_attributes&.[](attribute_key)
      else
        @conversation.respond_to?(attribute_key) ? @conversation.send(attribute_key) : @conversation[attribute_key]
      end
    elsif contact_filter
      return nil if @conversation.contact.blank?
      if contact_filter['attribute_type'] == 'additional_attributes'
        @conversation.contact.additional_attributes&.[](attribute_key)
      else
        @conversation.contact.respond_to?(attribute_key) ? @conversation.contact.send(attribute_key) : @conversation.contact[attribute_key]
      end
    elsif message_filter
      return nil if @options[:message].blank?
      if message_filter['attribute_type'] == 'standard'
        @options[:message].respond_to?(attribute_key) ? @options[:message].send(attribute_key) : @options[:message][attribute_key]
      end
    else
      custom_attribute_type = query_hash['custom_attribute_type'].presence || 'contact_attribute'
      if custom_attribute_type == 'conversation_attribute'
        @conversation.custom_attributes&.[](attribute_key)
      else
        @conversation.contact&.custom_attributes&.[](attribute_key)
      end
    end
  end

  def base_relation
    records = Conversation.where(id: @conversation.id).joins(
      'LEFT OUTER JOIN contacts on conversations.contact_id = contacts.id'
    ).joins(
      'LEFT OUTER JOIN messages on messages.conversation_id = conversations.id'
    )

    records = records.where(messages: { id: @options[:message].id }) if @options[:message].present?
    records
  end
end
