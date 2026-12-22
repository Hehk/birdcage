Model := [].{
	sol_62 : { id : Str, context_tokens : I64 }
	sol_62 = { id: "gpt-6.2-sol", context_tokens: 1_050_000 }

	active = sol_62
	safe_percentage = 75

	safe_input_tokens : I64 -> I64
	safe_input_tokens = |context_tokens| context_tokens * safe_percentage / 100
}

expect Model.safe_input_tokens(Model.sol_62.context_tokens) == 787_500
expect Model.safe_input_tokens(1_005) == 753
