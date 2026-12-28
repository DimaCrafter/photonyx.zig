const p = @import("photonyx");

const NoHandler = p.Job("no_handler", void);
const Twice = p.Job("twice", void);
const Spaces = p.Job("with spaces", void);
const Stored = p.Job("stored", void);
const Scheduled = p.Job("scheduled", u32);
const Cron = p.Job("cron", void);
const Steps = p.StepJob("steps", void, State);
const State = struct {};
const Failed = p.Job("failed", void);

pub export fn provide_jobs(jobs: *p.Jobs) void {
    jobs.add(setupNoHandler);
    jobs.add(setupTwice);
    jobs.add(setupTwice);
    jobs.add(setupSpaces);
    jobs.add(setupStored);
    jobs.add(setupScheduled);
    jobs.add(setupCron);
    jobs.add(setupSteps);
    jobs.add(setupFailed);
}

fn setupNoHandler(_: *NoHandler.Setup) !void {}

fn setupTwice(job: *Twice.Setup) !void {
    job.setHandler(run);
}

fn setupSpaces(job: *Spaces.Setup) !void {
    job.setHandler(run);
}

fn setupStored(job: *Stored.Setup) !void {
    job.durable = .{ .on_restart = .retry };
    job.setHandler(run);
}

fn setupScheduled(job: *Scheduled.Setup) !void {
    job.schedule = .{ .every_secs = 60 };
    job.setHandler(runScheduled);
}

fn setupCron(job: *Cron.Setup) !void {
    job.schedule = .{ .cron = "0 25 * * *" };
    job.setHandler(run);
}

fn setupSteps(job: *Steps.Setup) !void {
    job.addStep("copy", runStep, .{});
    job.addStep("copy", runStep, .{});
}

fn setupFailed(_: *Failed.Setup) !void {
    return error.LicenseNotFound;
}

fn run(_: *p.JobContext) !void {}

fn runScheduled(_: *p.JobContext, _: u32) !void {}

fn runStep(_: *p.JobContext, _: *State) !void {}
