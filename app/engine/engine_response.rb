module EngineResponse
  # Define the Struct class inside the module namespace.
  # We'll name it 'Result' to be used as ServiceResponse::Result.
  Result = Struct.new(:status,               # either :success or :error
                      :result_description,   # human readable explanation of the result, mostly we store error message here
                     ) do
    # You can add helper methods right here!

    # A simple factory method for successful results
    def self.success(result_description: nil)
      new(status: :success, result_description: result_description)
    end

    # A factory method for failed results
    # This requires error messages
    def self.failure(error:)
      new(status: :error, result_description: error)
    end

    # The instance method `success?` is already defined by the Struct's
    # attribute name, so we don't need to add it again.
  end

  # checker result (moved to the library; see lib/cafe_judge/checker_result.rb)
  CheckerResult = CafeJudge::CheckerResult
end
