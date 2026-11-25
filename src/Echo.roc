Echo := [].{
	Args : { text : Str }
	name = "echo"

	run : Args -> Str
	run = |args| args.text
}

expect Echo.run({ text: "Hello \"world\"\n🦜" }) == "Hello \"world\"\n🦜"
