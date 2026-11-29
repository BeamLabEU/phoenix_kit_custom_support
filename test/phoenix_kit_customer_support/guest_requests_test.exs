defmodule PhoenixKitCustomerSupport.GuestRequestsTest do
  # Settings and Application env are global: not async.
  use PhoenixKitCustomerSupport.DataCase, async: false

  import Swoosh.TestAssertions

  alias PhoenixKit.Settings
  alias PhoenixKitCustomerSupport.GuestRequests
  alias PhoenixKitCustomerSupport.Ticket
  alias PhoenixKitCustomerSupport.TicketComment

  @params %{
    "guest_name" => "Mari Maasikas",
    "guest_email" => " Mari@Example.com ",
    "title" => "Cannot find my order",
    "description" => "I ordered last week and nothing arrived."
  }

  setup do
    on_exit(fn ->
      Application.delete_env(:phoenix_kit_customer_support, :guest_request_check)
      Application.delete_env(:phoenix_kit_customer_support, :guest_rate_limit)
      Application.delete_env(:phoenix_kit_customer_support, :guest_link_max_age)
    end)

    :ok
  end

  defp enable do
    {:ok, _} = Settings.update_boolean_setting("customer_support_enabled", true)
    {:ok, _} = Settings.update_boolean_setting(GuestRequests.setting_key(), true)
    :ok
  end

  defp unique_params(extra \\ %{}) do
    n = System.unique_integer([:positive])

    @params
    |> Map.put("guest_email", "guest#{n}@example.com")
    |> Map.merge(extra)
  end

  defp staff_user do
    n = System.unique_integer([:positive])

    Repo.insert!(%PhoenixKit.Users.Auth.User{
      email: "staff#{n}@example.com",
      username: "staff_#{n}",
      hashed_password: "$2b$12$notarealhashjustenoughtosatisfythecolumn",
      is_active: true
    })
  end

  describe "off by default" do
    test "the setting defaults to off and submit refuses" do
      {:ok, _} = Settings.update_boolean_setting("customer_support_enabled", true)
      refute GuestRequests.enabled?()
      assert {:error, :disabled} = GuestRequests.submit(@params)
      assert Repo.aggregate(Ticket, :count) == 0
    end

    test "the setting alone is not enough while the module is off" do
      {:ok, _} = Settings.update_boolean_setting(GuestRequests.setting_key(), true)
      {:ok, _} = Settings.update_boolean_setting("customer_support_enabled", false)
      refute GuestRequests.enabled?()
    end
  end

  describe "submit/2" do
    setup do: enable()

    test "files an unverified guest ticket, normalises the email and mails a link" do
      assert {:ok, %Ticket{} = ticket} = GuestRequests.submit(@params, locale: "et")

      assert ticket.user_uuid == nil
      assert ticket.guest_email == "mari@example.com"
      assert ticket.guest_name == "Mari Maasikas"
      assert ticket.guest_verified_at == nil
      assert ticket.status == "open"
      assert ticket.metadata["guest_locale"] == "et"

      assert_email_sent(fn email ->
        assert [{_, "mari@example.com"}] = email.to
        assert email.text_body =~ "/support/requests/"
        # Unverified: none of the form's text reaches the address.
        refute email.subject =~ "Cannot find my order"
        refute email.text_body =~ "Cannot find my order"
        refute email.text_body =~ "Mari Maasikas"
        true
      end)
    end

    test "an unverified request is hidden from staff lists and counts until verified" do
      {:ok, ticket} = GuestRequests.submit(unique_params())

      assert PhoenixKitCustomerSupport.list_tickets() == []
      assert [_] = PhoenixKitCustomerSupport.list_tickets(include_unverified_guests: true)
      assert PhoenixKitCustomerSupport.get_stats().total == 0

      {:ok, verified} = GuestRequests.verify(ticket)
      assert %DateTime{} = verified.guest_verified_at
      assert [%{uuid: uuid}] = PhoenixKitCustomerSupport.list_tickets()
      assert uuid == ticket.uuid
      assert PhoenixKitCustomerSupport.get_stats().total == 1

      # Idempotent.
      assert {:ok, ^verified} = GuestRequests.verify(verified)
    end

    test "requires a name, a valid email, a title and a description" do
      assert {:error, %Ecto.Changeset{} = cs} =
               GuestRequests.submit(%{"guest_email" => "not-an-email"})

      errors = Map.new(cs.errors, fn {k, _} -> {k, true} end)

      assert errors[:guest_name] and errors[:guest_email] and errors[:title] and
               errors[:description]
    end

    test "a filled honeypot looks like success and stores and sends nothing" do
      params = Map.put(unique_params(), GuestRequests.honeypot_field(), "http://spam.example")
      assert {:ok, :discarded} = GuestRequests.submit(params)
      assert Repo.aggregate(Ticket, :count) == 0
      assert_no_email_sent()
    end

    test "the rate limit counts per address" do
      Application.put_env(:phoenix_kit_customer_support, :guest_rate_limit, per_address: 1)
      params = unique_params()

      assert {:ok, _} = GuestRequests.submit(params)
      assert {:error, :rate_limited} = GuestRequests.submit(params)
    end

    test "an invalid submission does not use up the address's allowance" do
      Application.put_env(:phoenix_kit_customer_support, :guest_rate_limit, per_address: 1)
      params = unique_params()

      for _ <- 1..3 do
        assert {:error, %Ecto.Changeset{}} = GuestRequests.submit(Map.put(params, "title", ""))
      end

      assert {:ok, %Ticket{}} = GuestRequests.submit(params)
    end

    test "NUL bytes from the form are dropped instead of failing the insert" do
      params = unique_params(%{"guest_name" => "Ma\0ri", "title" => "Lost\0 order"})
      assert {:ok, %Ticket{} = ticket} = GuestRequests.submit(params)
      assert ticket.guest_name == "Mari"
      assert ticket.title == "Lost order"
    end

    test "staff search finds a guest request by its email and name" do
      {:ok, ticket} = GuestRequests.submit(unique_params(%{"guest_name" => "Zebulon Quill"}))
      {:ok, _} = GuestRequests.verify(ticket)

      for term <- [ticket.guest_email, "zebulon"] do
        assert [found] = PhoenixKitCustomerSupport.list_tickets(search: term)
        assert found.uuid == ticket.uuid
      end
    end

    test "the description is bounded" do
      assert {:error, %Ecto.Changeset{} = cs} =
               GuestRequests.submit(
                 unique_params(%{"description" => String.duplicate("x", 10_001)})
               )

      assert cs.errors[:description]

      assert {:ok, _} =
               GuestRequests.submit(
                 unique_params(%{"description" => String.duplicate("x", 10_000)})
               )
    end

    test "the rate limit counts per peer address" do
      Application.put_env(:phoenix_kit_customer_support, :guest_rate_limit, per_peer: 1)
      peer = {10, 0, 0, System.unique_integer([:positive]) |> rem(250)}

      assert {:ok, _} = GuestRequests.submit(unique_params(), peer_ip: peer)
      assert {:error, :rate_limited} = GuestRequests.submit(unique_params(), peer_ip: peer)
    end

    test "the peer bucket is the visitor's network: IPv4-mapped IPv6 is its IPv4, IPv6 its /64" do
      Application.put_env(:phoenix_kit_customer_support, :guest_rate_limit, per_peer: 1)
      n = System.unique_integer([:positive]) |> rem(250)

      assert {:ok, _} = GuestRequests.submit(unique_params(), peer_ip: {10, 1, 2, n})

      assert {:error, :rate_limited} =
               GuestRequests.submit(unique_params(),
                 peer_ip: {0, 0, 0, 0, 0, 65_535, 2561, 512 + n}
               )

      # Two IPv4-mapped clients of one listener are different visitors.
      assert {:ok, _} =
               GuestRequests.submit(unique_params(), peer_ip: {0, 0, 0, 0, 0, 65_535, 2562, n})

      assert {:ok, _} = GuestRequests.submit(unique_params(), peer_ip: "2001:db8:#{n}::1")

      assert {:error, :rate_limited} =
               GuestRequests.submit(unique_params(), peer_ip: "2001:db8:#{n}::ffff")
    end

    test "the host check (captcha hook) can refuse, and a crashing hook refuses" do
      Application.put_env(
        :phoenix_kit_customer_support,
        :guest_request_check,
        {__MODULE__, :deny}
      )

      assert {:error, :rejected} = GuestRequests.submit(unique_params())

      Application.put_env(
        :phoenix_kit_customer_support,
        :guest_request_check,
        {__MODULE__, :boom}
      )

      assert {:error, :rejected} = GuestRequests.submit(unique_params())

      Application.put_env(
        :phoenix_kit_customer_support,
        :guest_request_check,
        {__MODULE__, :allow}
      )

      assert {:ok, %Ticket{}} = GuestRequests.submit(unique_params())
      assert_received {:host_check, :request, %{"title" => _}}

      assert :ok =
               GuestRequests.resend_links(" Guest@example.com ", params: %{"captcha" => "proof"})

      assert_received {:host_check, :resend,
                       %{"captcha" => "proof", "guest_email" => "guest@example.com"}}
    end
  end

  def deny(_params, _context), do: {:error, :captcha}
  def boom(_params, _context), do: raise("captcha service down")

  def allow(params, context) do
    send(self(), {:host_check, context.action, params})
    :ok
  end

  describe "verify/1" do
    setup do: enable()

    test "announces the ticket once, with the associations the staff list reads" do
      {:ok, ticket} = GuestRequests.submit(unique_params())
      PhoenixKitCustomerSupport.Events.subscribe_to_all()

      assert {:ok, verified} = GuestRequests.verify(ticket)
      assert verified.guest_verified_at
      assert_receive {:ticket_created, announced}
      assert announced.user == nil
      assert announced.assigned_to == nil

      assert {:ok, _} = GuestRequests.verify(ticket)
      refute_receive {:ticket_created, _}
    end
  end

  describe "create_ticket/2 broadcast" do
    test "announces the ticket with the associations the staff list reads" do
      user = staff_user()
      PhoenixKitCustomerSupport.Events.subscribe_to_all()

      {:ok, ticket} =
        PhoenixKitCustomerSupport.create_ticket(user.uuid, %{
          "title" => "Account ticket",
          "description" => "d"
        })

      ticket_uuid = ticket.uuid
      assert_receive {:ticket_created, %Ticket{uuid: ^ticket_uuid} = announced}
      assert announced.user.uuid == user.uuid
      assert announced.assigned_to == nil
    end
  end

  describe "links" do
    setup do: enable()

    test "a token resolves to its ticket" do
      {:ok, ticket} = GuestRequests.submit(unique_params())
      token = GuestRequests.access_token(ticket)

      assert {:ok, %Ticket{uuid: uuid}} = GuestRequests.ticket_from_token(token)
      assert uuid == ticket.uuid
      refute token =~ ticket.guest_email
    end

    test "the token carries a keyed tag of the email, not a plain hash of it" do
      {:ok, ticket} = GuestRequests.submit(unique_params())
      token = GuestRequests.access_token(ticket)

      [_, payload | _] = String.split(token, ".")

      {%{"e" => tag}, _signed_at, _max_age} =
        payload |> Base.url_decode64!(padding: false) |> :erlang.binary_to_term()

      plain =
        :crypto.hash(:sha256, ticket.guest_email)
        |> binary_part(0, 12)
        |> Base.url_encode64(padding: false)

      refute tag == plain
      assert {:ok, _} = GuestRequests.ticket_from_token(token)
    end

    test "a reply through an expired link is refused, even from an open page" do
      {:ok, ticket} = GuestRequests.submit(unique_params())
      token = GuestRequests.access_token(ticket)

      assert {:ok, _} = GuestRequests.reply(ticket, %{"content" => "one"}, token: token)

      Application.put_env(:phoenix_kit_customer_support, :guest_link_max_age, 1)
      Process.sleep(2_100)

      assert {:error, :expired} = GuestRequests.reply(ticket, %{"content" => "two"}, token: token)
      assert length(GuestRequests.list_comments(ticket)) == 1
    end

    test "a reply re-reads the ticket under its lock: a close that landed first wins" do
      {:ok, ticket} = GuestRequests.submit(unique_params())
      # The caller still holds the open struct; the row is already closed.
      ticket |> Ecto.Changeset.change(status: "closed") |> Repo.update!()

      assert {:error, :closed} = GuestRequests.reply(ticket, %{"content" => "late"})
      assert GuestRequests.list_comments(ticket) == []
    end

    test "an expired token is refused as expired" do
      {:ok, ticket} = GuestRequests.submit(unique_params())
      token = GuestRequests.access_token(ticket)

      Application.put_env(:phoenix_kit_customer_support, :guest_link_max_age, 1)
      Process.sleep(2_100)
      assert {:error, :expired} = GuestRequests.ticket_from_token(token)
    end

    test "tampered tokens, a changed guest email and non-guest tickets are invalid" do
      {:ok, ticket} = GuestRequests.submit(unique_params())
      token = GuestRequests.access_token(ticket)

      assert {:error, :invalid} = GuestRequests.ticket_from_token(token <> "x")
      assert {:error, :invalid} = GuestRequests.ticket_from_token(nil)

      ticket |> Ecto.Changeset.change(guest_email: "other@example.com") |> Repo.update!()
      assert {:error, :invalid} = GuestRequests.ticket_from_token(token)
      assert {:error, :invalid} = GuestRequests.verify(ticket)
      assert {:error, :invalid} = GuestRequests.reply(ticket, %{"content" => "stale"})
    end
  end

  test "a personal bulk update only includes that account's tickets" do
    user_uuid = Ecto.UUID.generate()
    owned = %Ticket{uuid: Ecto.UUID.generate(), user_uuid: user_uuid}
    guest = %Ticket{uuid: Ecto.UUID.generate(), guest_email: "guest@example.com"}
    PhoenixKitCustomerSupport.Events.subscribe_to_user_tickets(user_uuid)
    PhoenixKitCustomerSupport.Events.broadcast_tickets_bulk_updated([owned, guest], %{})
    assert_receive {:tickets_bulk_updated, [^owned], %{}}
  end

  describe "replies" do
    setup do: enable()

    test "a guest reply is a public comment without a user" do
      {:ok, ticket} = GuestRequests.submit(unique_params())

      assert {:ok, %TicketComment{} = comment} =
               GuestRequests.reply(ticket, %{"content" => "Any news?"})

      assert comment.user_uuid == nil
      refute comment.is_internal
      assert Repo.get!(Ticket, ticket.uuid).comment_count == 1
      assert [%{content: "Any news?"}] = GuestRequests.list_comments(ticket)
    end

    test "a NUL byte in a reply is dropped instead of failing the insert" do
      {:ok, ticket} = GuestRequests.submit(unique_params())
      assert {:ok, comment} = GuestRequests.reply(ticket, %{"content" => "Any\0 news?"})
      assert comment.content == "Any news?"
    end

    test "a closed ticket takes no reply; an empty one is a changeset error" do
      {:ok, ticket} = GuestRequests.submit(unique_params())
      assert {:error, %Ecto.Changeset{}} = GuestRequests.reply(ticket, %{"content" => ""})

      closed = ticket |> Ecto.Changeset.change(status: "closed") |> Repo.update!()
      assert {:error, :closed} = GuestRequests.reply(closed, %{"content" => "hello"})
    end

    test "an unverified request moved to an account is listed like an account ticket" do
      {:ok, ticket} = GuestRequests.submit(unique_params())
      user = staff_user()
      {:ok, _} = PhoenixKitCustomerSupport.update_ticket(ticket, %{user_uuid: user.uuid})

      assert ticket.uuid in Enum.map(PhoenixKitCustomerSupport.list_tickets(), & &1.uuid)
    end

    test "staff can move a guest request through its statuses and assign it" do
      {:ok, ticket} = GuestRequests.submit(unique_params())
      staff = staff_user()

      assert {:ok, ticket} = PhoenixKitCustomerSupport.start_progress(ticket, staff)
      assert ticket.status == "in_progress"
      assert {:ok, ticket} = PhoenixKitCustomerSupport.assign_ticket(ticket, staff.uuid, staff)
      assert ticket.assigned_to_uuid == staff.uuid
      assert {:ok, ticket} = PhoenixKitCustomerSupport.resolve_ticket(ticket, staff)
      assert {:ok, ticket} = PhoenixKitCustomerSupport.close_ticket(ticket, staff)
      assert ticket.status == "closed"
      assert {:error, :closed} = GuestRequests.reply(ticket, %{"content" => "hello"})
    end

    test "an account ticket still requires its user" do
      refute Ticket.changeset(%Ticket{}, %{
               "title" => "t",
               "description" => "d",
               "status" => "open"
             }).valid?
    end

    test "internal notes never reach the guest's comment list" do
      {:ok, ticket} = GuestRequests.submit(unique_params())
      staff = staff_user()

      {:ok, _} =
        PhoenixKitCustomerSupport.create_internal_note(ticket.uuid, staff.uuid, %{
          "content" => "secret"
        })

      assert GuestRequests.list_comments(ticket) == []
    end

    test "staff replies only mail verified guests" do
      {:ok, ticket} = GuestRequests.submit(unique_params())
      assert_email_sent()
      staff = staff_user()

      {:ok, _} =
        PhoenixKitCustomerSupport.create_comment(ticket.uuid, staff.uuid, %{
          "content" => "Looking"
        })

      assert_no_email_sent()
      {:ok, _} = GuestRequests.verify(ticket)

      {:ok, _} =
        PhoenixKitCustomerSupport.create_comment(ticket.uuid, staff.uuid, %{
          "content" => "Looking again"
        })

      assert_email_sent(fn email ->
        assert [{_, to}] = email.to
        assert to == ticket.guest_email
        assert email.text_body =~ "/support/requests/"
        refute email.text_body =~ "Looking"
        true
      end)
    end
  end

  describe "guest mail" do
    setup do
      enable()
      on_exit(fn -> Application.delete_env(:phoenix_kit, :from_email) end)
    end

    test "is sent from core's effective sender, including a configured one" do
      Application.put_env(:phoenix_kit, :from_email, "help@shop.example")
      {:ok, _} = GuestRequests.submit(unique_params())

      assert_email_sent(fn email ->
        assert {_name, "help@shop.example"} = email.from
        true
      end)
    end

    test "a line break in the title never reaches the reply subject" do
      {:ok, ticket} = GuestRequests.submit(unique_params(%{"title" => "Order\r\nBcc: x@y.z"}))
      assert_email_sent()
      {:ok, _} = GuestRequests.verify(ticket)

      {:ok, _} =
        PhoenixKitCustomerSupport.create_comment(ticket.uuid, staff_user().uuid, %{
          "content" => "On it"
        })

      assert_email_sent(fn email ->
        refute email.subject =~ ~r/[\r\n]/
        assert email.subject =~ "Order Bcc: x@y.z"
        true
      end)
    end
  end

  describe "resend_links/2" do
    setup do: enable()

    test "mails links for open requests and answers :ok for unknown addresses" do
      params = unique_params()
      {:ok, _} = GuestRequests.submit(params)
      assert_email_sent()

      assert :ok = GuestRequests.resend_links(String.upcase(params["guest_email"]))
      assert_email_sent(fn email -> email.text_body =~ "/support/requests/" end)

      assert :ok = GuestRequests.resend_links("nobody-#{System.unique_integer()}@example.com")
      assert_no_email_sent()
    end

    test "an unconfirmed request's title is not mailed; a confirmed one's is" do
      params = unique_params(%{"title" => "Visit evil.example now"})
      {:ok, ticket} = GuestRequests.submit(params)
      assert_email_sent()

      assert :ok = GuestRequests.resend_links(params["guest_email"])

      assert_email_sent(fn email ->
        refute email.text_body =~ "evil.example"
        assert email.text_body =~ "Unconfirmed request"
        true
      end)

      {:ok, _} = GuestRequests.verify(ticket)
      assert :ok = GuestRequests.resend_links(params["guest_email"])
      assert_email_sent(fn email -> email.text_body =~ "Visit evil.example now" end)
    end
  end
end
