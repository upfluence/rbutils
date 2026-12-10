module Upfluence
  module Tracing
    # The finished spans handed to the collectors. They are frozen, and so
    # are their attributes, events and links, since a span can be shared by
    # several collectors.
    module Record
      KINDS        = %i[internal server client producer consumer].freeze
      STATUS_CODES = %i[unset error ok].freeze

      Status = Struct.new(:code, :description, keyword_init: true)
      Event  = Struct.new(:name, :time, :attributes, keyword_init: true)
      Link   = Struct.new(:span_context, :attributes, keyword_init: true)

      UNSET_STATUS = Status.new(code: :unset).freeze

      Span = Struct.new(
        :name, :kind, :span_context, :parent, :start_time, :end_time,
        :attributes, :events, :links, :status, :scope, :resource,
        keyword_init: true
      ) do
        def duration
          end_time - start_time
        end
      end
    end
  end
end
