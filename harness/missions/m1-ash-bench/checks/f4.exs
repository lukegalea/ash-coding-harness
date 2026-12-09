# Check for f4-note-by-tag: public tag attribute, :by_tag read action with
# a required tag argument, filter correctness, strangers still forbidden.
Code.require_file(Path.join(__DIR__, "_helper.exs"))

owner = Check.owner()
stranger = Check.stranger()

a = Check.attr(:tag)
act = Check.action(:by_tag)
arg = Check.arg(:by_tag, :tag)

n_a = Ash.create!(Harness.Note, %{text: "tag-a", tag: "a"}, action: :record, actor: owner)
_b = Ash.create!(Harness.Note, %{text: "tag-b", tag: "b"}, action: :record, actor: owner)

read_a = Harness.Note |> Ash.Query.for_read(:by_tag, %{tag: "a"}, actor: owner) |> Ash.read!()
ids = Enum.map(read_a, & &1.id)

stranger_read = Harness.Note |> Ash.Query.for_read(:by_tag, %{tag: "a"}, actor: stranger) |> Ash.read()

ok =
  a != nil and a.public? == true and act != nil and act.type == :read and
    arg != nil and arg.allow_nil? == false and
    ids == [n_a.id] and match?({:error, %Ash.Error.Forbidden{}}, stranger_read)

Check.report("f4-note-by-tag", ok,
  "attr=#{inspect(a != nil && a.public?)} act=#{inspect(act != nil && act.type)} " <>
    "arg=#{inspect(arg != nil && arg.allow_nil?)} ids=#{inspect(ids)} " <>
    "stranger=#{inspect(elem(stranger_read, 0))}"
)
