defmodule PhoenixKitCustomerSupport do
  @moduledoc """
  Context for managing support tickets, comments, and attachments.

  Provides complete API for the customer support ticketing system including
  CRUD operations, status workflow, comment threading with internal notes,
  file attachments, and audit trail.

  ## Features

  - **Ticket Management**: Create, update, delete tickets
  - **Status Workflow**: open → in_progress → resolved → closed
  - **Assignment**: Assign tickets to support staff
  - **Comment System**: Public comments and internal notes
  - **File Attachments**: Multiple files per ticket/comment
  - **Audit Trail**: Complete status change history

  ## Status Flow

  - `open` - New ticket, awaiting assignment or response
  - `in_progress` - Being worked on by support staff
  - `resolved` - Issue resolved, awaiting confirmation
  - `closed` - Ticket closed (resolved or abandoned)

  ## Examples

      # Create a ticket
      {:ok, ticket} = PhoenixKitCustomerSupport.create_ticket(user_uuid, %{
        title: "Cannot login",
        description: "I get an error when trying to login..."
      })

      # Assign to support staff
      {:ok, ticket} = PhoenixKitCustomerSupport.assign_ticket(ticket, staff_user_uuid, current_user)

      # Start working on it
      {:ok, ticket} = PhoenixKitCustomerSupport.start_progress(ticket, current_user)

      # Add a public comment
      {:ok, comment} = PhoenixKitCustomerSupport.create_comment(ticket.uuid, staff_user_uuid, %{
        content: "We're looking into this issue."
      })

      # Add an internal note (hidden from customer)
      {:ok, note} = PhoenixKitCustomerSupport.create_internal_note(ticket.uuid, staff_user_uuid, %{
        content: "Customer seems frustrated. Need to escalate."
      })

      # Resolve the ticket
      {:ok, ticket} = PhoenixKitCustomerSupport.resolve_ticket(ticket, current_user, "Fixed in v2.0.1")
  """

  use PhoenixKit.Module
  use Gettext, backend: PhoenixKitCustomerSupport.Gettext

  import Ecto.Query, warn: false

  alias PhoenixKit.Dashboard.Tab

  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Date, as: UtilsDate

  alias PhoenixKitCustomerSupport.{
    Events,
    GuestRequests,
    Ticket,
    TicketAttachment,
    TicketComment,
    TicketStatusHistory
  }

  # ============================================================================
  # Module Status
  # ============================================================================

  @impl PhoenixKit.Module
  @doc """
  Checks if the Customer Support module is enabled.

  ## Examples

      iex> enabled?()
      false
  """
  def enabled? do
    Settings.get_boolean_setting("customer_support_enabled", false)
  rescue
    _ -> false
  end

  @impl PhoenixKit.Module
  @doc """
  Enables the Customer Support module.

  ## Examples

      iex> enable_system()
      {:ok, %Setting{}}
  """
  def enable_system do
    result =
      Settings.update_boolean_setting_with_module(
        "customer_support_enabled",
        true,
        "customer_support"
      )

    refresh_dashboard_tabs()
    result
  end

  @impl PhoenixKit.Module
  @doc """
  Disables the Customer Support module.

  ## Examples

      iex> disable_system()
      {:ok, %Setting{}}
  """
  def disable_system do
    result =
      Settings.update_boolean_setting_with_module(
        "customer_support_enabled",
        false,
        "customer_support"
      )

    refresh_dashboard_tabs()
    result
  end

  defp refresh_dashboard_tabs do
    if PhoenixKit.Dashboard.Registry.initialized?() do
      PhoenixKit.Dashboard.Registry.load_defaults()
    end
  end

  @impl PhoenixKit.Module
  @doc """
  Gets the current Customer Support module configuration and stats.

  ## Examples

      iex> get_config()
      %{enabled: false, total_tickets: 0, open_tickets: 0, ...}
  """
  def get_config do
    %{
      enabled: enabled?(),
      total_tickets: count_tickets(),
      open_tickets: count_tickets_by_status("open"),
      in_progress_tickets: count_tickets_by_status("in_progress"),
      resolved_tickets: count_tickets_by_status("resolved"),
      closed_tickets: count_tickets_by_status("closed"),
      comments_enabled: Settings.get_boolean_setting("customer_support_comments_enabled", true),
      internal_notes_enabled:
        Settings.get_boolean_setting("customer_support_internal_notes_enabled", true),
      attachments_enabled:
        Settings.get_boolean_setting("customer_support_attachments_enabled", true),
      allow_reopen: Settings.get_boolean_setting("customer_support_allow_reopen", true),
      allow_anonymous_requests:
        Settings.get_boolean_setting("customer_support_allow_anonymous_requests", false)
    }
  end

  @doc "Returns stats for the module card on the admin Modules page."
  def module_stats do
    config = get_config()

    [
      %{label: gettext("Total"), value: config[:total_tickets] || 0},
      %{label: gettext("Open"), value: config[:open_tickets] || 0},
      %{label: gettext("In Progress"), value: config[:in_progress_tickets] || 0}
    ]
  end

  defp count_tickets do
    Ticket |> exclude_unverified_guests() |> repo().aggregate(:count, :uuid)
  rescue
    _ -> 0
  end

  defp count_tickets_by_status(status) do
    from(t in Ticket, where: t.status == ^status)
    |> exclude_unverified_guests()
    |> repo().aggregate(:count)
  rescue
    _ -> 0
  end

  # ============================================================================
  # Module Behaviour Callbacks
  # ============================================================================

  @impl PhoenixKit.Module
  def module_key, do: "customer_support"

  @impl PhoenixKit.Module
  def module_name, do: "Customer Support"

  @impl PhoenixKit.Module
  def version, do: "0.5.0"

  @impl PhoenixKit.Module
  def route_module, do: PhoenixKitCustomerSupport.Routes

  # Declares this module's own migration chain — V1 adopts the 4 ticket
  # tables' current core-created shape; its one real change is relaxing
  # `phoenix_kit_ticket_status_history.changed_by_uuid` to nullable.
  @impl PhoenixKit.Module
  def migration_module, do: PhoenixKitCustomerSupport.Migrations

  @doc """
  The places in this module's tables that point at a stored file; see
  `PhoenixKitCustomerSupport.FileReferences`.
  """
  @impl PhoenixKit.Module
  def file_references, do: PhoenixKitCustomerSupport.FileReferences.pairs()

  @doc """
  The manifest of this module's tables, for `mix phoenix_kit.repair` and
  `mix phoenix_kit.doctor`; see `PhoenixKitCustomerSupport.ExpectedSchema`.
  """
  @impl PhoenixKit.Module
  def expected_schema, do: PhoenixKitCustomerSupport.ExpectedSchema

  @impl PhoenixKit.Module
  def css_sources, do: [:phoenix_kit_customer_support]

  @impl PhoenixKit.Module
  def permission_metadata do
    %{
      key: "customer_support",
      label: "Customer Support",
      icon: "hero-lifebuoy",
      description: "Support ticket management and customer communication"
    }
  end

  @impl PhoenixKit.Module
  def admin_tabs do
    [
      Tab.new!(
        id: :admin_customer_support,
        label: "Customer Support",
        icon: "hero-lifebuoy",
        path: "customer-support",
        priority: 620,
        level: :admin,
        permission: "customer_support",
        match: :prefix,
        group: :admin_modules,
        subtab_display: :when_active,
        highlight_with_subtabs: false,
        gettext_backend: PhoenixKitCustomerSupport.Gettext
      ),
      Tab.new!(
        id: :admin_customer_support_tickets,
        label: "Tickets",
        icon: "hero-ticket",
        path: "customer-support/tickets",
        priority: 621,
        level: :admin,
        permission: "customer_support",
        parent: :admin_customer_support,
        match: :prefix,
        gettext_backend: PhoenixKitCustomerSupport.Gettext
      )
    ]
  end

  @impl PhoenixKit.Module
  def settings_tabs do
    [
      Tab.new!(
        id: :admin_settings_customer_support,
        label: "Customer Support",
        icon: "hero-lifebuoy",
        path: "customer-support",
        priority: 923,
        level: :admin,
        parent: :admin_settings,
        permission: "customer_support",
        gettext_backend: PhoenixKitCustomerSupport.Gettext
      )
    ]
  end

  @impl PhoenixKit.Module
  def user_dashboard_tabs do
    [
      Tab.new!(
        id: :dashboard_customer_support_tickets,
        label: "My Tickets",
        icon: "hero-ticket",
        path: "customer-support/tickets",
        priority: 800,
        match: :prefix,
        group: :account,
        gettext_backend: PhoenixKitCustomerSupport.Gettext
      )
    ]
  end

  # ============================================================================
  # Ticket CRUD Operations
  # ============================================================================

  @doc """
  Creates a new ticket.

  ## Parameters

  - `user_uuid` - Customer who created the ticket
  - `attrs` - Ticket attributes (title, description)

  ## Examples

      iex> create_ticket(user_uuid, %{title: "Bug report", description: "Something is wrong"})
      {:ok, %Ticket{}}

      iex> create_ticket(user_uuid, %{title: ""})
      {:error, %Ecto.Changeset{}}
  """
  def create_ticket(user_uuid, attrs) when is_binary(user_uuid) do
    create_ticket_with_uuid(user_uuid, attrs)
  end

  defp create_ticket_with_uuid(user_uuid, attrs) do
    attrs =
      attrs
      |> Map.put("user_uuid", user_uuid)
      |> Map.put("status", "open")

    repo().transaction(fn ->
      case %Ticket{}
           |> Ticket.changeset(attrs)
           |> repo().insert() do
        {:ok, ticket} ->
          create_status_history(ticket.uuid, user_uuid, nil, "open", nil)
          # Preloaded like the staff list's rows: the List page prepends the
          # broadcast ticket and reads `ticket.user` / `ticket.assigned_to`.
          Events.broadcast_ticket_created(repo().preload(ticket, [:user, :assigned_to]))
          ticket

        {:error, changeset} ->
          repo().rollback(changeset)
      end
    end)
  end

  @doc """
  Updates an existing ticket.

  ## Parameters

  - `ticket` - Ticket struct to update
  - `attrs` - Attributes to update

  ## Examples

      iex> update_ticket(ticket, %{title: "Updated Title"})
      {:ok, %Ticket{}}
  """
  def update_ticket(%Ticket{} = ticket, attrs) do
    ticket
    |> Ticket.changeset(attrs)
    |> repo().update()
    |> case do
      {:ok, updated_ticket} ->
        Events.broadcast_ticket_updated(updated_ticket)
        {:ok, updated_ticket}

      error ->
        error
    end
  end

  @doc """
  Deletes a ticket and all related data.

  ## Parameters

  - `ticket` - Ticket struct to delete

  ## Examples

      iex> delete_ticket(ticket)
      {:ok, %Ticket{}}
  """
  def delete_ticket(%Ticket{} = ticket) do
    repo().delete(ticket)
  end

  @doc """
  Gets a single ticket by ID with optional preloads.

  Raises `Ecto.NoResultsError` if ticket not found.

  ## Parameters

  - `id` - Ticket ID (UUIDv7)
  - `opts` - Options
    - `:preload` - List of associations to preload

  ## Examples

      iex> get_ticket!("018e3c4a-...")
      %Ticket{}

      iex> get_ticket!("018e3c4a-...", preload: [:user, :assigned_to, :comments])
      %Ticket{user: %User{}, assigned_to: %User{}, comments: [...]}
  """
  def get_ticket!(id, opts \\ []) do
    preloads = Keyword.get(opts, :preload, [])

    Ticket
    |> repo().get!(id)
    |> repo().preload(preloads)
  end

  @doc """
  Gets a single ticket by ID. Returns nil if not found.
  """
  def get_ticket(id, opts \\ []) do
    preloads = Keyword.get(opts, :preload, [])

    case repo().get(Ticket, id) do
      nil -> nil
      ticket -> repo().preload(ticket, preloads)
    end
  end

  @doc """
  Gets a single ticket by slug.

  ## Parameters

  - `slug` - Ticket slug
  - `opts` - Options
    - `:preload` - List of associations to preload

  ## Examples

      iex> get_ticket_by_slug("cannot-login-to-my-account")
      %Ticket{}
  """
  def get_ticket_by_slug(slug, opts \\ []) when is_binary(slug) do
    preloads = Keyword.get(opts, :preload, [])

    Ticket
    |> where([t], t.slug == ^slug)
    |> repo().one()
    |> case do
      nil -> nil
      ticket -> repo().preload(ticket, preloads)
    end
  end

  @doc """
  Lists tickets with optional filtering and pagination.

  ## Parameters

  - `opts` - Options
    - `:user_uuid` - Filter by customer (ticket creator)
    - `:assigned_to_uuid` - Filter by assigned handler
    - `:status` - Filter by status (open/in_progress/resolved/closed)
    - `:search` - Search in title and description
    - `:page` - Page number (default: 1)
    - `:per_page` - Items per page (default: 20)
    - `:preload` - Associations to preload
    - `:include_unverified_guests` - also return guest requests whose email
      was never verified (hidden by default, see
      `PhoenixKitCustomerSupport.GuestRequests`)

  ## Examples

      iex> list_tickets()
      [%Ticket{}, ...]

      iex> list_tickets(status: "open", assigned_to_uuid: nil)
      [%Ticket{}, ...]
  """
  def list_tickets(opts \\ []) do
    user_uuid = Keyword.get(opts, :user_uuid)
    assigned_to_uuid = Keyword.get(opts, :assigned_to_uuid)
    status = Keyword.get(opts, :status)
    search = Keyword.get(opts, :search)
    preloads = Keyword.get(opts, :preload, [])
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 20)

    Ticket
    |> maybe_filter_by_user(user_uuid)
    |> maybe_filter_by_assigned_to(assigned_to_uuid)
    |> maybe_filter_by_status(status)
    |> maybe_search_tickets(search)
    |> then(fn query ->
      if Keyword.get(opts, :include_unverified_guests, false),
        do: query,
        else: exclude_unverified_guests(query)
    end)
    |> order_by([t], desc: t.inserted_at)
    |> paginate(page, per_page)
    |> repo().all()
    |> repo().preload(preloads)
  end

  @doc """
  Lists unassigned tickets (where assigned_to_uuid is nil).
  """
  def list_unassigned_tickets(opts \\ []) do
    opts = Keyword.put(opts, :assigned_to_uuid, nil)
    list_tickets(opts)
  end

  @doc """
  Lists tickets assigned to a specific handler.
  """
  def list_tickets_assigned_to(handler_uuid, opts \\ []) when is_binary(handler_uuid) do
    list_tickets(Keyword.put(opts, :assigned_to_uuid, handler_uuid))
  end

  @doc """
  Lists tickets created by a specific user.
  """
  def list_user_tickets(user_uuid, opts \\ []) when is_binary(user_uuid) do
    list_tickets(Keyword.put(opts, :user_uuid, user_uuid))
  end

  # ============================================================================
  # Status Transitions
  # ============================================================================

  @doc """
  Assigns a ticket to a support staff member.

  If the ticket is open, it will be moved to in_progress.

  ## Parameters

  - `ticket` - Ticket to assign
  - `handler_uuid` - UUID of the support staff
  - `changed_by` - User making the change

  ## Examples

      iex> assign_ticket(ticket, handler_uuid, current_user)
      {:ok, %Ticket{assigned_to_uuid: handler_uuid}}
  """
  def assign_ticket(%Ticket{} = ticket, handler_uuid, changed_by)
      when is_binary(handler_uuid) do
    changed_by_uuid = get_user_uuid(changed_by)
    old_assignee_uuid = ticket.assigned_to_uuid

    repo().transaction(fn ->
      attrs = %{assigned_to_uuid: handler_uuid}

      # If ticket is open, move to in_progress
      {attrs, new_status} =
        if ticket.status == "open" do
          {Map.put(attrs, :status, "in_progress"), "in_progress"}
        else
          {attrs, nil}
        end

      case update_ticket(ticket, attrs) do
        {:ok, updated_ticket} ->
          handler_label = describe_user(handler_uuid)

          # Always log the assignment in status history. If status also changed,
          # encode the transition as from→to; otherwise from == to so the template
          # can render it as a pure assignment event.
          {from_status, to_status} =
            if new_status, do: {ticket.status, new_status}, else: {ticket.status, ticket.status}

          create_status_history(
            ticket.uuid,
            changed_by_uuid,
            from_status,
            to_status,
            "Assigned to #{handler_label}"
          )

          Events.broadcast_ticket_assigned(updated_ticket, old_assignee_uuid, handler_uuid)

          updated_ticket

        {:error, changeset} ->
          repo().rollback(changeset)
      end
    end)
  end

  defp describe_user(user_uuid) when is_binary(user_uuid) do
    case repo().get(PhoenixKit.Users.Auth.User, user_uuid) do
      %{email: email} -> email
      _ -> user_uuid
    end
  end

  @doc """
  Moves ticket to in_progress status.

  ## Parameters

  - `ticket` - Ticket to update
  - `changed_by` - User making the change

  ## Examples

      iex> start_progress(ticket, current_user)
      {:ok, %Ticket{status: "in_progress"}}
  """
  def start_progress(%Ticket{} = ticket, changed_by) do
    transition_status(ticket, "in_progress", changed_by)
  end

  @doc """
  Resolves a ticket.

  ## Parameters

  - `ticket` - Ticket to resolve
  - `changed_by` - User making the change
  - `reason` - Optional resolution reason

  ## Examples

      iex> resolve_ticket(ticket, current_user, "Fixed in version 2.0.1")
      {:ok, %Ticket{status: "resolved"}}
  """
  def resolve_ticket(%Ticket{} = ticket, changed_by, reason \\ nil) do
    transition_status(ticket, "resolved", changed_by, reason)
  end

  @doc """
  Closes a ticket.

  ## Parameters

  - `ticket` - Ticket to close
  - `changed_by` - User making the change
  - `reason` - Optional close reason

  ## Examples

      iex> close_ticket(ticket, current_user, "No response from customer")
      {:ok, %Ticket{status: "closed"}}
  """
  def close_ticket(%Ticket{} = ticket, changed_by, reason \\ nil) do
    transition_status(ticket, "closed", changed_by, reason)
  end

  @doc """
  Reopens a closed or resolved ticket.

  ## Parameters

  - `ticket` - Ticket to reopen
  - `changed_by` - User making the change
  - `reason` - Optional reopen reason

  ## Examples

      iex> reopen_ticket(ticket, current_user, "Issue still occurring")
      {:ok, %Ticket{status: "open"}}
  """
  def reopen_ticket(%Ticket{} = ticket, changed_by, reason \\ nil) do
    if Settings.get_boolean_setting("customer_support_allow_reopen", true) do
      transition_status(ticket, "open", changed_by, reason)
    else
      {:error, :reopen_not_allowed}
    end
  end

  defp transition_status(%Ticket{} = ticket, new_status, changed_by, reason \\ nil) do
    changed_by_uuid = get_user_uuid(changed_by)
    old_status = ticket.status

    if Ticket.valid_transition?(old_status, new_status) do
      repo().transaction(fn ->
        attrs = %{status: new_status}

        attrs =
          case new_status do
            "resolved" ->
              Map.put(attrs, :resolved_at, UtilsDate.utc_now())

            "closed" ->
              Map.put(attrs, :closed_at, UtilsDate.utc_now())

            "open" ->
              Map.merge(attrs, %{resolved_at: nil, closed_at: nil})

            _ ->
              attrs
          end

        case ticket
             |> Ticket.changeset(attrs)
             |> repo().update() do
          {:ok, updated_ticket} ->
            create_status_history(ticket.uuid, changed_by_uuid, old_status, new_status, reason)
            Events.broadcast_ticket_status_changed(updated_ticket, old_status, new_status)
            updated_ticket

          {:error, changeset} ->
            repo().rollback(changeset)
        end
      end)
    else
      {:error, :invalid_transition}
    end
  end

  defp create_status_history(ticket_uuid, changed_by_uuid, from_status, to_status, reason) do
    %TicketStatusHistory{}
    |> TicketStatusHistory.changeset(%{
      ticket_uuid: ticket_uuid,
      changed_by_uuid: changed_by_uuid,
      from_status: from_status,
      to_status: to_status,
      reason: reason
    })
    |> repo().insert()
  end

  # ============================================================================
  # Comments
  # ============================================================================

  @doc """
  Creates a public comment on a ticket.

  ## Parameters

  - `ticket_uuid` - ID of the ticket
  - `user_uuid` - ID of the commenter
  - `attrs` - Comment attributes (content, optional parent_id)

  ## Examples

      iex> create_comment(ticket.uuid, user_uuid, %{content: "Thanks for looking into this!"})
      {:ok, %TicketComment{}}
  """
  def create_comment(ticket_uuid, user_uuid, attrs) when is_binary(user_uuid) do
    attrs =
      attrs
      |> ensure_string_keys()
      |> Map.put("ticket_uuid", ticket_uuid)
      |> Map.put("user_uuid", user_uuid)
      |> Map.put("is_internal", false)

    attrs = maybe_calculate_depth(attrs)

    repo().transaction(fn ->
      case %TicketComment{}
           |> TicketComment.changeset(attrs)
           |> repo().insert() do
        {:ok, comment} ->
          increment_comment_count(ticket_uuid)
          ticket = repo().get(Ticket, ticket_uuid)
          {comment, ticket}

        {:error, changeset} ->
          repo().rollback(changeset)
      end
    end)
    |> case do
      {:ok, {comment, ticket}} ->
        Events.broadcast_comment_created(comment, ticket)

        # A staff (or account) reply on a guest request mails the guest a
        # fresh link: they have no account to be notified through.
        if ticket && Ticket.guest?(ticket), do: GuestRequests.notify_reply(ticket, comment)
        {:ok, comment}

      error ->
        error
    end
  end

  @doc """
  Creates an internal note on a ticket (visible only to support staff).

  ## Parameters

  - `ticket_uuid` - ID of the ticket
  - `user_uuid` - ID of the staff member
  - `attrs` - Note attributes (content)

  ## Examples

      iex> create_internal_note(ticket.uuid, staff_uuid, %{content: "Customer seems frustrated"})
      {:ok, %TicketComment{is_internal: true}}
  """
  def create_internal_note(ticket_uuid, user_uuid, attrs) when is_binary(user_uuid) do
    attrs =
      attrs
      |> ensure_string_keys()
      |> Map.put("ticket_uuid", ticket_uuid)
      |> Map.put("user_uuid", user_uuid)
      |> Map.put("is_internal", true)

    attrs = maybe_calculate_depth(attrs)

    %TicketComment{}
    |> TicketComment.changeset(attrs)
    |> repo().insert()
    |> case do
      {:ok, comment} ->
        ticket = repo().get(Ticket, ticket_uuid)
        Events.broadcast_internal_note_created(comment, ticket)
        {:ok, comment}

      error ->
        error
    end
  end

  @doc """
  Updates a comment.
  """
  def update_comment(%TicketComment{} = comment, attrs) do
    comment
    |> TicketComment.changeset(attrs)
    |> repo().update()
  end

  @doc """
  Deletes a comment.
  """
  def delete_comment(%TicketComment{} = comment) do
    repo().transaction(fn ->
      case repo().delete(comment) do
        {:ok, deleted} ->
          unless comment.is_internal do
            decrement_comment_count(comment.ticket_uuid)
          end

          deleted

        {:error, changeset} ->
          repo().rollback(changeset)
      end
    end)
  end

  @doc """
  Gets a comment by ID.
  """
  def get_comment!(id, opts \\ []) do
    preloads = Keyword.get(opts, :preload, [])

    TicketComment
    |> repo().get!(id)
    |> repo().preload(preloads)
  end

  @doc """
  Lists public comments for a ticket (excludes internal notes).
  """
  def list_public_comments(ticket_uuid, opts \\ []) do
    preloads = Keyword.get(opts, :preload, [:user])

    from(c in TicketComment,
      where: c.ticket_uuid == ^ticket_uuid and c.is_internal == false,
      order_by: [asc: c.inserted_at]
    )
    |> repo().all()
    |> repo().preload(preloads)
  end

  @doc """
  Lists all comments for a ticket (includes internal notes). For staff use only.
  """
  def list_all_comments(ticket_uuid, opts \\ []) do
    preloads = Keyword.get(opts, :preload, [:user])

    from(c in TicketComment,
      where: c.ticket_uuid == ^ticket_uuid,
      order_by: [asc: c.inserted_at]
    )
    |> repo().all()
    |> repo().preload(preloads)
  end

  @doc """
  Lists only internal notes for a ticket.
  """
  def list_internal_notes(ticket_uuid, opts \\ []) do
    preloads = Keyword.get(opts, :preload, [:user])

    from(c in TicketComment,
      where: c.ticket_uuid == ^ticket_uuid and c.is_internal == true,
      order_by: [asc: c.inserted_at]
    )
    |> repo().all()
    |> repo().preload(preloads)
  end

  defp maybe_calculate_depth(attrs) do
    parent_uuid = Map.get(attrs, "parent_uuid") || Map.get(attrs, :parent_uuid)

    if parent_uuid do
      parent = repo().get!(TicketComment, parent_uuid)
      Map.put(attrs, "depth", parent.depth + 1)
    else
      Map.put(attrs, "depth", 0)
    end
  end

  defp increment_comment_count(ticket_uuid) do
    from(t in Ticket, where: t.uuid == ^ticket_uuid)
    |> repo().update_all(inc: [comment_count: 1])
  end

  defp decrement_comment_count(ticket_uuid) do
    from(t in Ticket, where: t.uuid == ^ticket_uuid)
    |> repo().update_all(inc: [comment_count: -1])
  end

  defp ensure_string_keys(map) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} -> {k, v}
    end)
  end

  # ============================================================================
  # Attachments
  # ============================================================================

  @doc """
  Attaches a file to a ticket.

  ## Parameters

  - `ticket_uuid` - ID of the ticket
  - `file_uuid` - UUID of the uploaded file
  - `opts` - Options
    - `:position` - Display order (default: auto-calculated)
    - `:caption` - Optional caption

  ## Examples

      iex> add_attachment_to_ticket(ticket.uuid, file.uuid, caption: "Error screenshot")
      {:ok, %TicketAttachment{}}
  """
  def add_attachment_to_ticket(ticket_uuid, file_uuid, opts \\ []) do
    position = Keyword.get(opts, :position) || next_ticket_attachment_position(ticket_uuid)
    caption = Keyword.get(opts, :caption)

    %TicketAttachment{}
    |> TicketAttachment.changeset(%{
      ticket_uuid: ticket_uuid,
      file_uuid: file_uuid,
      position: position,
      caption: caption
    })
    |> repo().insert()
  end

  @doc """
  Attaches a file to a comment.
  """
  def add_attachment_to_comment(comment_uuid, file_uuid, opts \\ []) do
    position = Keyword.get(opts, :position) || next_comment_attachment_position(comment_uuid)
    caption = Keyword.get(opts, :caption)

    %TicketAttachment{}
    |> TicketAttachment.changeset(%{
      comment_uuid: comment_uuid,
      file_uuid: file_uuid,
      position: position,
      caption: caption
    })
    |> repo().insert()
  end

  @doc """
  Removes an attachment.
  """
  def remove_attachment(attachment_uuid) do
    attachment = repo().get!(TicketAttachment, attachment_uuid)
    repo().delete(attachment)
  end

  @doc """
  Lists attachments for a ticket.
  """
  def list_ticket_attachments(ticket_uuid, opts \\ []) do
    preloads = Keyword.get(opts, :preload, [:file])

    from(a in TicketAttachment,
      where: a.ticket_uuid == ^ticket_uuid and is_nil(a.comment_uuid),
      order_by: [asc: a.position]
    )
    |> repo().all()
    |> repo().preload(preloads)
  end

  @doc """
  Lists attachments for a comment.
  """
  def list_comment_attachments(comment_uuid, opts \\ []) do
    preloads = Keyword.get(opts, :preload, [:file])

    from(a in TicketAttachment,
      where: a.comment_uuid == ^comment_uuid,
      order_by: [asc: a.position]
    )
    |> repo().all()
    |> repo().preload(preloads)
  end

  defp next_ticket_attachment_position(ticket_uuid) do
    from(a in TicketAttachment,
      where: a.ticket_uuid == ^ticket_uuid and is_nil(a.comment_uuid),
      select: coalesce(max(a.position), 0)
    )
    |> repo().one()
    |> Kernel.+(1)
  end

  defp next_comment_attachment_position(comment_uuid) do
    from(a in TicketAttachment,
      where: a.comment_uuid == ^comment_uuid,
      select: coalesce(max(a.position), 0)
    )
    |> repo().one()
    |> Kernel.+(1)
  end

  # ============================================================================
  # Status History
  # ============================================================================

  @doc """
  Gets the status history for a ticket.
  """
  def get_status_history(ticket_uuid, opts \\ []) do
    preloads = Keyword.get(opts, :preload, [:changed_by])

    from(h in TicketStatusHistory,
      where: h.ticket_uuid == ^ticket_uuid,
      order_by: [asc: h.inserted_at]
    )
    |> repo().all()
    |> repo().preload(preloads)
  end

  # ============================================================================
  # Statistics
  # ============================================================================

  @doc """
  Gets ticket statistics.
  """
  def get_stats do
    %{
      total: count_tickets(),
      open: count_tickets_by_status("open"),
      in_progress: count_tickets_by_status("in_progress"),
      resolved: count_tickets_by_status("resolved"),
      closed: count_tickets_by_status("closed"),
      unassigned: count_unassigned_tickets()
    }
  end

  defp count_unassigned_tickets do
    from(t in Ticket, where: is_nil(t.assigned_to_uuid) and t.status in ["open", "in_progress"])
    |> exclude_unverified_guests()
    |> repo().aggregate(:count)
  rescue
    _ -> 0
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  @doc false
  # A guest request stays out of staff lists and counts until its requester
  # opened the emailed link (`GuestRequests.verify/1`): an open guest form
  # otherwise lets anyone fill the queue with unverifiable addresses.
  def exclude_unverified_guests(query) do
    # Only a ticket that is still a guest's: one moved to an account
    # (`user_uuid` set) shows like any account ticket.
    where(
      query,
      [t],
      not is_nil(t.user_uuid) or is_nil(t.guest_email) or not is_nil(t.guest_verified_at)
    )
  end

  defp maybe_filter_by_user(query, nil), do: query

  defp maybe_filter_by_user(query, user_uuid) when is_binary(user_uuid) do
    where(query, [t], t.user_uuid == ^user_uuid)
  end

  defp maybe_filter_by_assigned_to(query, nil), do: query

  defp maybe_filter_by_assigned_to(query, :unassigned) do
    where(query, [t], is_nil(t.assigned_to_uuid))
  end

  defp maybe_filter_by_assigned_to(query, assigned_to_uuid) when is_binary(assigned_to_uuid) do
    where(query, [t], t.assigned_to_uuid == ^assigned_to_uuid)
  end

  defp maybe_filter_by_status(query, nil), do: query

  defp maybe_filter_by_status(query, status) when is_binary(status) do
    where(query, [t], t.status == ^status)
  end

  defp maybe_filter_by_status(query, statuses) when is_list(statuses) do
    where(query, [t], t.status in ^statuses)
  end

  defp maybe_search_tickets(query, nil), do: query
  defp maybe_search_tickets(query, ""), do: query

  defp maybe_search_tickets(query, search) do
    search_pattern = "%#{search}%"
    # A guest request has no user to search by: match its name and email.
    where(
      query,
      [t],
      ilike(t.title, ^search_pattern) or ilike(t.description, ^search_pattern) or
        ilike(t.guest_email, ^search_pattern) or ilike(t.guest_name, ^search_pattern)
    )
  end

  defp paginate(query, page, per_page) do
    offset = (page - 1) * per_page

    query
    |> limit(^per_page)
    |> offset(^offset)
  end

  defp get_user_uuid(%{uuid: uuid}), do: uuid
  defp get_user_uuid(uuid) when is_binary(uuid), do: uuid
  defp get_user_uuid(_), do: nil

  defp repo do
    PhoenixKit.RepoHelper.repo()
  end
end
