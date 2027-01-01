defmodule AshBilling.SetupCheckoutTest do
  use ExUnit.Case, async: true

  @opts [
    mode: :setup,
    success_url: "https://example.invalid/ok",
    cancel_url: "https://example.invalid/back",
    api_key: "test",
    req_opts: [plug: {Req.Test, __MODULE__}]
  ]

  test "setup sends customer and method types without any billable lines" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/v1/checkout/sessions"
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      assert URI.decode_query(body) == %{
               "mode" => "setup",
               "currency" => "usd",
               "customer" => "cus_org",
               "client_reference_id" => "org",
               "metadata[org]" => "org",
               "payment_method_types[0]" => "card",
               "payment_method_types[1]" => "us_bank_account",
               "success_url" => @opts[:success_url],
               "cancel_url" => @opts[:cancel_url]
             }

      Req.Test.json(conn, %{id: "cs_test", url: "https://example.invalid/setup"})
    end)

    assert {:ok, %{id: "cs_test", url: "https://example.invalid/setup"}} =
             AshBilling.create_checkout_session(
               "cus_org",
               @opts ++
                 [
                   currency: "usd",
                   client_reference_id: "org",
                   metadata: %{org: "org"},
                   payment_method_types: ["card", "us_bank_account"]
                 ]
             )

    event = %{
      "type" => "checkout.session.completed",
      "data" => %{"object" => %{"mode" => "setup", "customer" => "cus_org"}}
    }

    assert {:ok, :no_customer_resource} = AshBilling.WebhookSync.sync_event(event, [])
  end

  test "invalid setup input fails before calling Stripe" do
    for key <- [:price, :line_items, :quantity, :subscription_data, :payment_intent_data] do
      assert {:error, :conflicting_setup_options} =
               AshBilling.create_checkout_session("cus_org", Keyword.put(@opts, key, nil))
    end

    assert {:error, :no_customer_id} =
             AshBilling.create_checkout_session("", Keyword.put(@opts, :mode, "setup"))

    assert {:error, :invalid_payment_method_types} =
             AshBilling.create_checkout_session("cus_org", @opts ++ [payment_method_types: []])

    assert {:error, :invalid_currency} =
             AshBilling.create_checkout_session("cus_org", @opts ++ [currency: "x"])
  end
end
