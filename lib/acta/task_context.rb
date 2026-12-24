# frozen_string_literal: true

module Acta
  # One invocation wraps one complete task. The wrapper may establish a
  # tenant or shard but cannot skip work or accidentally run it twice.
  class TaskContext
    def register(&wrapper)
      raise ConfigurationError, "around_task requires a block" unless wrapper
      raise ConfigurationError, "around_task is already configured" if @wrapper
      @wrapper = wrapper
    end

    def run(operation)
      return yield unless @wrapper

      owner = Fiber.current
      called = false
      result = failure = nil
      task = lambda do
        if called || !owner.equal?(Fiber.current)
          raise ConfigurationError, "Run the Acta task exactly once, synchronously"
        end
        called = true
        result = yield
      rescue StandardError => error
        failure = error
        raise
      end

      @wrapper.call(operation, task)
      raise failure if failure
      raise ConfigurationError, "around_task skipped #{operation}" unless called
      result
    ensure
      owner = nil
    end
  end

  TASK_CONTEXT = TaskContext.new

  def self.around_task(&wrapper)
    TASK_CONTEXT.register(&wrapper)
  end
end
