defmodule TokenFlow.Backup do
  @moduledoc """
  Backups of the data directory, made while the service runs.

  A backup is the folder `backups/<time in UTC>` of the data directory, with a
  backup of TempoDB in `db/` and the `journal.json` that belongs to it. It gets
  this name only once it is complete. After a crash a folder whose name ends in
  `.partial` may be left, which can be deleted.

  It is never changed again, so it can be copied elsewhere at any time. TempoDB
  does not open it: `restore/2` makes a data directory of it.
  """

  require Logger

  alias TokenFlow.Journal

  @folder "backups"

  @doc """
  Makes a backup and returns its name. `now` is in Unix seconds.

  Only for `TokenFlow.Store`: TempoDB must have all batches of the journal, and
  neither may change meanwhile.
  """
  @spec create(TempoDB.db(), Journal.t(), Path.t(), integer()) ::
          {:ok, String.t()} | {:error, term()}
  def create(db, journal, data_dir, now) do
    folder = Path.join(data_dir, @folder)
    name = now |> DateTime.from_unix!() |> Calendar.strftime("%Y-%m-%dT%H%M%SZ")
    path = Path.join(folder, name)

    result =
      if File.exists?(path), do: {:error, :eexist}, else: write(db, journal, folder, path)

    case result do
      :ok ->
        {:ok, name}

      {:error, reason} = error ->
        Logger.error("Backup failed: #{kind(reason)}")
        error
    end
  end

  defp write(db, journal, folder, path) do
    partial = path <> ".partial"

    result =
      with :ok <- File.mkdir_p(partial),
           {:ok, _} <- TempoDB.backup(db, Path.join(partial, "db")),
           :ok <- Journal.write(Path.join(partial, "journal.json"), journal),
           :ok <- File.rename(partial, path),
           :ok <- Journal.sync_directory(folder),
           do: Journal.sync_directory(Path.dirname(folder))

    if result != :ok, do: File.rm_rf(partial)
    result
  end

  defp kind(reason) when is_atom(reason), do: reason
  defp kind(reason) when is_tuple(reason) and is_atom(elem(reason, 0)), do: elem(reason, 0)
  defp kind(_reason), do: :unknown

  @doc """
  Puts a backup into a data directory without `db/` and `journal.json`, while the
  service is stopped. The backup stays as it is.

  `backup` is the name of one in `data_dir`, or a path. Fails with `:not_empty` if
  there is data already, and with `:no_backup` if there is no such backup.
  """
  @spec restore(Path.t(), Path.t()) :: :ok | {:error, term()}
  def restore(backup, data_dir) do
    backup = Path.expand(backup, Path.join(data_dir, @folder))
    db = Path.join(data_dir, "db")
    target = Path.join(data_dir, "journal.json")

    # The journal comes last: a start refuses TempoDB without it.
    with {:ok, %Journal{} = journal} <- Journal.read(Path.join(backup, "journal.json")),
         :ok <- if(File.exists?(target) or File.exists?(db), do: {:error, :not_empty}, else: :ok),
         {:ok, _} <- Application.ensure_all_started(:tempo_db),
         {:ok, _} <- TempoDB.restore(Path.join(backup, "db"), db) do
      Journal.write(target, journal)
    else
      {:ok, nil} -> {:error, :no_backup}
      error -> error
    end
  end

  @doc "Like `restore/2`, into the data directory of the settings, for a command line."
  @spec restore!(Path.t()) :: :ok
  def restore!(backup) do
    %{data_dir: data_dir} = Application.fetch_env!(:token_flow, :settings)

    case restore(backup, data_dir) do
      :ok -> IO.puts("Restored #{backup}")
      {:error, reason} -> raise "cannot restore #{backup}: #{inspect(reason)}"
    end
  end
end
