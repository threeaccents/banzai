defmodule BanzaiTest.TestToken do
  defstruct [:name, :processed]
end

defmodule BanzaiTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  describe "new/2" do
    test "creates a pipeline with the given token" do
      pipeline = Banzai.new(%{value: 1})

      assert pipeline.token == %{value: 1}
      assert pipeline.funcs == []
      assert pipeline.error == nil
      assert pipeline.__META__.failed_step == nil
      assert is_binary(pipeline.__META__.id)
    end

    test "merges initial_state into the token" do
      pipeline = Banzai.new(%{value: 1}, %{extra: "data"})

      assert pipeline.token == %{value: 1, extra: "data"}
    end

    test "initial_state overrides matching token keys" do
      pipeline = Banzai.new(%{value: 1}, %{value: 99})

      assert pipeline.token == %{value: 99}
    end

    test "generates a unique UUID for each pipeline" do
      pipeline_a = Banzai.new(%{})
      pipeline_b = Banzai.new(%{})

      refute pipeline_a.__META__.id == pipeline_b.__META__.id
    end
  end

  describe "step/2" do
    test "adds a step function to the pipeline" do
      func = fn token -> {:ok, token} end

      pipeline =
        Banzai.new(%{})
        |> Banzai.step(func)

      assert length(pipeline.funcs) == 1
    end

    test "accumulates multiple steps" do
      pipeline =
        Banzai.new(%{})
        |> Banzai.step(fn token -> {:ok, token} end)
        |> Banzai.step(fn token -> {:ok, token} end)
        |> Banzai.step(fn token -> {:ok, token} end)

      assert length(pipeline.funcs) == 3
    end
  end

  describe "run/1" do
    test "executes steps in order and returns the final token" do
      result =
        Banzai.new(%{value: 0})
        |> Banzai.step(fn token -> {:ok, %{token | value: token.value + 10}} end)
        |> Banzai.step(fn token -> {:ok, %{token | value: token.value * 2}} end)
        |> Banzai.step(fn token -> {:ok, %{token | value: token.value + 5}} end)
        |> Banzai.run()

      assert result == {:ok, %{value: 25}}
    end

    test "returns {:ok, token} when all steps succeed" do
      assert {:ok, %{status: :done}} =
               Banzai.new(%{status: :pending})
               |> Banzai.step(fn _token -> {:ok, %{status: :done}} end)
               |> Banzai.run()
    end

    test "returns {:error, reason} when a step fails" do
      {result, _log} =
        with_log(fn ->
          Banzai.new(%{})
          |> Banzai.step(fn _token -> {:error, :something_went_wrong} end)
          |> Banzai.run()
        end)

      assert result == {:error, :something_went_wrong}
    end

    test "stops execution at the first failing step" do
      test_pid = self()

      {result, _log} =
        with_log(fn ->
          Banzai.new(%{value: 0})
          |> Banzai.step(fn token ->
            send(test_pid, {:step, 1})
            {:ok, %{token | value: 1}}
          end)
          |> Banzai.step(fn _token ->
            send(test_pid, {:step, 2})
            {:error, :failed}
          end)
          |> Banzai.step(fn token ->
            send(test_pid, {:step, 3})
            {:ok, %{token | value: 3}}
          end)
          |> Banzai.run()
        end)

      assert result == {:error, :failed}
      assert_received {:step, 1}
      assert_received {:step, 2}
      refute_received {:step, 3}
    end

    test "passes updated token from one step to the next" do
      {:ok, token} =
        Banzai.new(%{items: []})
        |> Banzai.step(fn token -> {:ok, %{token | items: [:a | token.items]}} end)
        |> Banzai.step(fn token -> {:ok, %{token | items: [:b | token.items]}} end)
        |> Banzai.step(fn token -> {:ok, %{token | items: [:c | token.items]}} end)
        |> Banzai.run()

      assert token.items == [:c, :b, :a]
    end

    test "handles error with a string reason" do
      {result, _log} =
        with_log(fn ->
          Banzai.new(%{})
          |> Banzai.step(fn _token -> {:error, "detailed error message"} end)
          |> Banzai.run()
        end)

      assert result == {:error, "detailed error message"}
    end

    test "handles error with a complex reason" do
      error = %{code: :validation_failed, fields: [:email, :name]}

      {result, _log} =
        with_log(fn ->
          Banzai.new(%{})
          |> Banzai.step(fn _token -> {:error, error} end)
          |> Banzai.run()
        end)

      assert result == {:error, error}
    end

    test "returns error when a step returns an invalid response" do
      {result, _log} =
        with_log(fn ->
          Banzai.new(%{})
          |> Banzai.step(fn _token -> :not_a_valid_response end)
          |> Banzai.run()
        end)

      assert {:error, msg} = result
      assert msg =~ "invalid response"
    end

    test "works with an empty pipeline (no steps)" do
      {:ok, token} =
        Banzai.new(%{value: 42})
        |> Banzai.run()

      assert token == %{value: 42}
    end

    test "works with struct tokens" do
      {:ok, token} =
        Banzai.new(%BanzaiTest.TestToken{name: "test", processed: false})
        |> Banzai.step(fn token -> {:ok, %{token | processed: true}} end)
        |> Banzai.run()

      assert token.processed == true
      assert token.name == "test"
    end
  end

  describe "run/1 logging" do
    test "logs step failure and action failure on error" do
      log =
        capture_log(fn ->
          Banzai.new(%{})
          |> Banzai.step(fn _token -> {:error, :boom} end)
          |> Banzai.run()
        end)

      assert log =~ "Banzai step failed"
      assert log =~ "Banzai action failed"
    end

    test "logs step failure for each failing step" do
      log =
        capture_log(fn ->
          Banzai.new(%{})
          |> Banzai.step(fn token -> {:ok, token} end)
          |> Banzai.step(fn _token -> {:error, :step_2_failed} end)
          |> Banzai.run()
        end)

      assert log =~ "Banzai step failed"
      assert log =~ "Banzai action failed"
    end

    test "logs invalid response from a step" do
      log =
        capture_log(fn ->
          Banzai.new(%{})
          |> Banzai.step(fn _token -> :oops end)
          |> Banzai.run()
        end)

      assert log =~ "invalid response"
    end

    test "does not log errors on success" do
      log =
        capture_log(fn ->
          Banzai.new(%{})
          |> Banzai.step(fn token -> {:ok, token} end)
          |> Banzai.run()
        end)

      refute log =~ "Banzai step failed"
      refute log =~ "Banzai action failed"
    end
  end

  describe "keys_to_atoms/1" do
    test "converts string keys to atoms in a flat map" do
      assert Banzai.keys_to_atoms(%{"name" => "Alice", "age" => 30}) ==
               %{name: "Alice", age: 30}
    end

    test "leaves atom keys unchanged" do
      assert Banzai.keys_to_atoms(%{name: "Alice"}) == %{name: "Alice"}
    end

    test "handles mixed string and atom keys" do
      input = Map.put(%{"age" => 30}, :name, "Alice")

      assert Banzai.keys_to_atoms(input) == %{name: "Alice", age: 30}
    end

    test "recursively converts nested maps" do
      input = %{"user" => %{"name" => "Alice", "address" => %{"city" => "Miami"}}}

      assert Banzai.keys_to_atoms(input) ==
               %{user: %{name: "Alice", address: %{city: "Miami"}}}
    end

    test "converts string keys inside lists" do
      input = %{"users" => [%{"name" => "Alice"}, %{"name" => "Bob"}]}

      assert Banzai.keys_to_atoms(input) ==
               %{users: [%{name: "Alice"}, %{name: "Bob"}]}
    end

    test "handles structs by converting nested values but preserving the struct" do
      input = %BanzaiTest.TestToken{name: %{"first" => "Alice"}, processed: false}
      result = Banzai.keys_to_atoms(input)

      assert %BanzaiTest.TestToken{} = result
      assert result.name == %{first: "Alice"}
      assert result.processed == false
    end

    test "passes through scalar values unchanged" do
      assert Banzai.keys_to_atoms("hello") == "hello"
      assert Banzai.keys_to_atoms(42) == 42
      assert Banzai.keys_to_atoms(nil) == nil
      assert Banzai.keys_to_atoms(true) == true
    end

    test "handles empty maps and lists" do
      assert Banzai.keys_to_atoms(%{}) == %{}
      assert Banzai.keys_to_atoms([]) == []
    end
  end

  describe "use Banzai" do
    defmodule SuccessAction do
      use Banzai

      @impl Banzai
      def perform(params) do
        %{input: params.input}
        |> new(%{})
        |> step(fn token -> {:ok, Map.put(token, :result, token.input * 2)} end)
        |> run()
      end
    end

    defmodule FailingAction do
      use Banzai

      @impl Banzai
      def perform(_params) do
        %{value: 0}
        |> new(%{})
        |> step(fn _token -> {:error, :always_fails} end)
        |> run()
      end
    end

    defmodule MultiStepAction do
      use Banzai

      @impl Banzai
      def perform(params) do
        %{value: params.value}
        |> new(%{})
        |> step(&add_ten/1)
        |> step(&double/1)
        |> run()
      end

      defp add_ten(token), do: {:ok, %{token | value: token.value + 10}}
      defp double(token), do: {:ok, %{token | value: token.value * 2}}
    end

    test "module implementing Banzai returns {:ok, token} on success" do
      assert {:ok, %{input: 5, result: 10}} = SuccessAction.perform(%{input: 5})
    end

    test "module implementing Banzai returns {:error, reason} on failure" do
      {result, _log} =
        with_log(fn ->
          FailingAction.perform(%{})
        end)

      assert result == {:error, :always_fails}
    end

    test "module with named step functions executes correctly" do
      assert {:ok, %{value: 60}} = MultiStepAction.perform(%{value: 20})
    end
  end

  describe "use Banzai, log: false" do
    defmodule LoggedAction do
      use Banzai

      embedded_schema do
        field(:value, :integer)
      end

      @impl Banzai
      def perform(%{steps: steps}) do
        steps
        |> Enum.reduce(new(%__MODULE__{}, %{}), &step(&2, &1))
        |> run()
      end
    end

    defmodule SilentAction do
      use Banzai, log: false

      embedded_schema do
        field(:value, :integer)
      end

      @impl Banzai
      def perform(%{steps: steps}) do
        steps
        |> Enum.reduce(new(%__MODULE__{}, %{}), &step(&2, &1))
        |> run()
      end
    end

    @log_opts [
      format: "[$level] $message $metadata\n",
      metadata: [:action_id, :action_name, :step_index, :total_steps, :failed_step, :error]
    ]

    defp succeed(token), do: {:ok, %{token | value: 1}}
    defp fail(_token), do: {:error, :boom}

    test "an action without the option logs its start, its outcome and the failed step" do
      {result, log} =
        with_log(@log_opts, fn -> LoggedAction.perform(%{steps: [&succeed/1]}) end)

      assert result == {:ok, %LoggedAction{value: 1}}

      assert [started, completed] = String.split(log, "\n", trim: true)

      assert started =~
               ~r/^\[info\] Starting Banzai action action_id=\S+ action_name=LoggedAction total_steps=1/

      assert completed =~
               ~r/^\[info\] Banzai action completed successfully action_id=\S+ action_name=LoggedAction total_steps=1/

      {result, log} =
        with_log(@log_opts, fn -> LoggedAction.perform(%{steps: [&succeed/1, &fail/1]}) end)

      assert result == {:error, :boom}

      assert [_started, step_failed, action_failed] = String.split(log, "\n", trim: true)

      assert step_failed =~
               ~r/^\[error\] Banzai step failed action_id=\S+ step_index=2 error=:boom/

      assert action_failed =~
               ~r/^\[error\] Banzai action failed action_id=\S+ action_name=LoggedAction failed_step=2 error=:boom/
    end

    test "an action with log: false returns the same results and logs nothing" do
      assert with_log(fn -> SilentAction.perform(%{steps: [&succeed/1]}) end) ==
               {{:ok, %SilentAction{value: 1}}, ""}

      assert with_log(fn -> SilentAction.perform(%{steps: [&succeed/1, &fail/1]}) end) ==
               {{:error, :boom}, ""}
    end

    test "an invalid response is logged also with log: false" do
      {result, log} =
        with_log(@log_opts, fn -> SilentAction.perform(%{steps: [fn _token -> :oops end]}) end)

      assert {:error, "Banzai step returned invalid response" <> _} = result

      assert log =~
               ~r/^\[error\] Banzai step returned invalid response action_id=\S+ action_name=SilentAction step_index=1/

      refute log =~ "Starting Banzai action"
      refute log =~ "Banzai action failed"
    end

    test "the token the pipeline starts with decides for the whole run" do
      to_logged = fn _token -> {:ok, %LoggedAction{}} end
      to_silent = fn _token -> {:ok, %SilentAction{}} end

      assert with_log(fn -> SilentAction.perform(%{steps: [to_logged, &fail/1]}) end) ==
               {{:error, :boom}, ""}

      log = capture_log(fn -> LoggedAction.perform(%{steps: [to_silent, &fail/1]}) end)

      assert log =~ "Banzai step failed"
      assert log =~ "Banzai action failed"
    end

    test "a plain map and a struct of a module that does not use Banzai log" do
      for token <- [%{}, %BanzaiTest.TestToken{}] do
        log = capture_log(fn -> token |> Banzai.new() |> Banzai.run() end)

        assert log =~ "Starting Banzai action"
        assert log =~ "Banzai action completed successfully"
      end
    end

    @tag :tmp_dir
    test "the option of a module that is not loaded yet is found", %{tmp_dir: tmp_dir} do
      [{module, binary}] =
        Code.compile_string("""
        defmodule BanzaiTest.UnloadedAction do
          use Banzai, log: false
          embedded_schema do: field(:value, :integer)
          def perform(_params), do: {:ok, nil}
        end
        """)

      tmp_dir |> Path.join("#{module}.beam") |> File.write!(binary)
      Code.prepend_path(tmp_dir)
      on_exit(fn -> Code.delete_path(tmp_dir) end)

      token = struct!(module)
      :code.delete(module)
      :code.purge(module)

      refute :erlang.module_loaded(module)
      assert capture_log(fn -> token |> Banzai.new() |> Banzai.run() end) == ""
    end

    test "an unknown option or a value that is not a literal boolean does not compile" do
      for opts <- [
            "log: nil",
            "log: :info",
            "log: @log",
            "logs: false",
            "log: false, level: :info",
            "@opts"
          ] do
        code = "defmodule BanzaiTest.InvalidOption do use Banzai, #{opts} end"

        error = assert_raise ArgumentError, fn -> Code.compile_string(code) end

        assert error.message =~
                 "use Banzai accepts one option, :log, with a literal true or false"

        assert error.message =~ opts
      end
    end
  end
end
