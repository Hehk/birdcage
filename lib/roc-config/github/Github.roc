import config.Files
import config.Yaml

Github := [].{
	Workflow : { name : Str, on : List(Event), jobs : Dict(Str, Job) }
	Event : [Push, PullRequest]
	Job : { runs_on : [UbuntuLatest, Ubuntu2404], timeout : [Default, Minutes(U16)], steps : List(Step) }
	Step : [Run(Str), Uses({ action : Str, ref : Str, inputs : List((Str, Yaml)) })]
	Rule : Workflow -> List(Files.Issue)

	checkout : Str -> Step
	checkout = |ref| Uses({ action: "actions/checkout", ref, inputs: [("persist-credentials", Flag(False))] })

	uses : Str, Str -> Step
	uses = |action, ref| Uses({ action, ref, inputs: [] })

	validate : Workflow, List(Rule) -> List(Files.Issue)
	validate = |workflow, rules| rules.join_map(|rule| rule(workflow))

	require_pinned_actions : Files.Severity -> Rule
	require_pinned_actions = |severity| |workflow| workflow.jobs.to_list().join_map(
		|(id, job)| job.steps.join_map(
			|step| match step {
				Uses({ action, ref, .. }) if !is_sha(ref) => [Files.issue(severity, "${id}: ${action}@${ref} is not pinned to a commit")]
				_ => []
			},
		),
	)

	require_job_timeout : Files.Severity -> Rule
	require_job_timeout = |severity| |workflow| workflow.jobs.to_list().join_map(
		|(id, job)| match job.timeout {
			Default => [Files.issue(severity, "${id}: no job timeout")]
			Minutes(_) => []
		},
	)

	yaml : Workflow -> Str
	yaml = |workflow| Yaml.encode(
		Map([
			("name", Text(workflow.name)),
			("on", Seq(workflow.on.map(event_yaml))),
			("permissions", Map([("contents", Text("read"))])),
			("jobs", Map(workflow.jobs.to_list().map(|(id, job)| (id, job_yaml(job))))),
		]),
	)
}

is_sha : Str -> Bool
is_sha = |ref| {
	bytes = ref.with_ascii_lowercased().to_utf8()
	bytes.len() == 40 and bytes.all(|c| (c >= 'a' and c <= 'f') or (c >= '0' and c <= '9'))
}

event_yaml : Github.Event -> Yaml
event_yaml = |event| match event {
	Push => Text("push")
	PullRequest => Text("pull_request")
}

job_yaml : Github.Job -> Yaml
job_yaml = |job| {
	runner = match job.runs_on {
		UbuntuLatest => "ubuntu-latest"
		Ubuntu2404 => "ubuntu-24.04"
	}
	fields = [("runs-on", Text(runner))]
	timed = match job.timeout {
		Default => fields
		Minutes(n) => fields.append(("timeout-minutes", Number(n.to_u64())))
	}
	Map(timed.append(("steps", Seq(job.steps.map(step_yaml)))))
}

step_yaml : Github.Step -> Yaml
step_yaml = |step| match step {
	Run(command) => Map([("run", Text(command))])
	Uses({ action, ref, inputs }) => {
		fields = [("uses", Text("${action}@${ref}"))]
		Map(if (inputs.is_empty()) fields else fields.append(("with", Map(inputs))))
	}
}

expect {
	job = { runs_on: UbuntuLatest, timeout: Default, steps: [Github.checkout("v7"), Run("just test")] }
	workflow = { name: "CI", on: [Push], jobs: Dict.single("test", job) }
	rules = [Github.require_pinned_actions(Error), Github.require_job_timeout(Warning)]
	Github.validate(workflow, rules) == [Error("test: actions/checkout@v7 is not pinned to a commit"), Warning("test: no job timeout")]
}

expect {
	pinned = Github.checkout("a".repeat(40))
	unpinned = Github.uses("example/setup", "z".repeat(40))
	job = { runs_on: UbuntuLatest, timeout: Minutes(5), steps: [pinned, unpinned] }
	workflow = { name: "CI", on: [Push], jobs: Dict.single("test", job) }
	rules = [Github.require_job_timeout(Error), Github.require_pinned_actions(Warning)]
	match Github.validate(workflow, rules) {
		[Warning(message)] => message.contains("example/setup")
		_ => False
	}
}
