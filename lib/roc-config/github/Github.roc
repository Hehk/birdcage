import config.Config
import config.Yaml

Github := [].{
	Workflow : { name : Str, on : List(Event), jobs : Dict(JobId, Job) }
	Event : [Push, PullRequest]
	Job : { runs_on : [UbuntuLatest, Ubuntu2404], timeout : [Default, Minutes(U16)], steps : List(Step) }
	Step : [Run(Str), Uses({ action : Str, ref : Str, inputs : List((Str, Yaml)) })]
	Rule : Workflow -> List(Config.Issue)

	JobId :: { value : Str }.{
		parse : Str -> Try(JobId, [Empty, InvalidStart, InvalidChar])
		parse = |value| {
			match value.to_utf8() {
				[] => Err(Empty)
				[first, ..] if !id_start(first) => Err(InvalidStart)
				[_, .. as rest] if !rest.all(id_char) => Err(InvalidChar)
				_ => Ok(JobId.{ value })
			}
		}

		from_quote : Str -> Try(JobId, [BadQuotedBytes(Str)])
		from_quote = |value| parse(value).map_err(
			|problem| match problem {
				Empty => BadQuotedBytes("A job ID cannot be empty.")
				InvalidStart => BadQuotedBytes("A job ID must start with an ASCII letter or underscore.")
				InvalidChar => BadQuotedBytes("A job ID can only contain ASCII letters, digits, underscores and hyphens.")
			},
		)

		to_str : JobId -> Str
		to_str = |id| id.value

		is_eq : JobId, JobId -> Bool
		is_eq = |a, b| a.value == b.value

		to_hash : JobId, Hasher -> Hasher
		to_hash = |id, hasher| id.value.to_hash(hasher)
	}

	checkout : Str -> Step
	checkout = |ref| Uses({ action: "actions/checkout", ref, inputs: [("persist-credentials", Flag(False))] })

	uses : Str, Str -> Step
	uses = |action, ref| Uses({ action, ref, inputs: [] })

	workflow : Workflow -> Config.File
	workflow = |ci| workflow_with_rules(ci, [require_pinned_actions(Error), require_job_timeout(Warning)])

	workflow_with_rules : Workflow, List(Rule) -> Config.File
	workflow_with_rules = |ci, rules| {
		Config.text(yaml(ci))
			.report(validate(ci))
			.report(rules.join_map(|rule| rule(ci)))
	}

	require_pinned_actions : Config.Severity -> Rule
	require_pinned_actions = |severity| |ci| ci.jobs.to_list().join_map(
		|(id, job)| job.steps.join_map(
			|step| match step {
				Uses({ action, ref, .. }) if !is_sha(ref) => [Config.issue(severity, "${id.to_str()}: ${action}@${ref} is not pinned to a commit")]
				_ => []
			},
		),
	)

	require_job_timeout : Config.Severity -> Rule
	require_job_timeout = |severity| |ci| ci.jobs.to_list().join_map(
		|(id, job)| match job.timeout {
			Default => [Config.issue(severity, "${id.to_str()}: no job timeout")]
			Minutes(_) => []
		},
	)
}

validate : Github.Workflow -> List(Config.Issue)
validate = |ci| {
	var $issues = []
	if ci.on.is_empty() {
		$issues = $issues.append(Error("workflow has no triggers"))
	}
	if ci.jobs.is_empty() {
		$issues = $issues.append(Error("workflow has no jobs"))
	}
	for (id, job) in ci.jobs.to_list() {
		if job.steps.is_empty() {
			$issues = $issues.append(Error("${id.to_str()}: no steps"))
		}
	}
	$issues
}

id_start : U8 -> Bool
id_start = |c| (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_'

id_char : U8 -> Bool
id_char = |c| id_start(c) or c == '-' or (c >= '0' and c <= '9')

yaml : Github.Workflow -> Str
yaml = |ci| Yaml.encode(
	Map([
		("name", Text(ci.name)),
		("on", Seq(ci.on.map(event_yaml))),
		("permissions", Map([("contents", Text("read"))])),
		("jobs", Map(ci.jobs.to_list().map(|(id, job)| (id.to_str(), job_yaml(job))))),
	]),
)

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
	file = Github.workflow(workflow)
	file.content().contains("actions/checkout@v7") and file.issues() == [Error("test: actions/checkout@v7 is not pinned to a commit"), Warning("test: no job timeout")]
}

expect {
	pinned = Github.checkout("a".repeat(40))
	unpinned = Github.uses("example/setup", "z".repeat(40))
	job = { runs_on: UbuntuLatest, timeout: Minutes(5), steps: [pinned, unpinned] }
	workflow = { name: "CI", on: [Push], jobs: Dict.single("test", job) }
	rules = [Github.require_job_timeout(Error), Github.require_pinned_actions(Warning)]
	match Github.workflow_with_rules(workflow, rules).issues() {
		[Warning(message)] => message.contains("example/setup")
		_ => False
	}
}

expect {
	job = { runs_on: UbuntuLatest, timeout: Default, steps: [] }
	ci = { name: "CI", on: [], jobs: Dict.single("lint", job) }
	file = Github.workflow_with_rules(ci, [])
	file.content().contains("steps: []") and file.issues() == [Error("workflow has no triggers"), Error("lint: no steps")]
}

expect Github.workflow({ name: "CI", on: [Push], jobs: Dict.empty() }).issues() == [Error("workflow has no jobs")]

expect Github.JobId.parse("") == Err(Empty)
expect ["0test", "-lint", "é"].all(|raw| Github.JobId.parse(raw) == Err(InvalidStart))
expect ["a.b", "test job", "test/", "café"].all(|raw| Github.JobId.parse(raw) == Err(InvalidChar))

expect {
	jobs : Dict(Github.JobId, Str)
	jobs = Dict.single("_Build-2", "build")
	match Github.JobId.parse("_Build-2") {
		Ok(id) => id.to_str() == "_Build-2" and jobs.get(id) == Ok("build")
		Err(_) => False
	}
}
