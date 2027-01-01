require "rails_helper"

RSpec.configure do |config|
  config.openapi_root = Rails.root.join("swagger").to_s

  config.openapi_specs = {
    "v1/swagger.yaml" => {
      openapi: "3.0.1",
      info: {
        title: "Cafe Grader API",
        version: "v1",
        description: "API for the Cafe Grader online judge platform"
      },
      paths: {},
      servers: [
        { url: "{server}", variables: { server: { default: "https://your-server.example.com", description: "Server URL" } } }
      ],
      components: {
        securitySchemes: {
          bearer: {
            type: :http,
            scheme: :bearer,
            bearerFormat: "JWT"
          }
        },
        schemas: {
          Error: {
            type: :object, additionalProperties: false,
            properties: {
              error: { type: :string },
              hint: { type: :string }
            },
            required: %w[error]
          },
          ValidationError: {
            type: :object, additionalProperties: false,
            properties: {
              error: { type: :string },
              details: { type: :array, items: { type: :string } }
            },
            required: %w[error]
          },
          Attachment: {
            type: :object, additionalProperties: false, nullable: true,
            properties: {
              id: { type: :integer, description: "Attachment id (use with the file delete endpoint)" },
              filename: { type: :string },
              byte_size: { type: :integer }
            },
            required: %w[id filename byte_size]
          },
          DatasetAdmin: {
            type: :object, additionalProperties: false,
            properties: {
              id: { type: :integer },
              problem_id: { type: :integer },
              name: { type: :string },
              live: { type: :boolean, description: "Whether this is the problem's live (grading) dataset" },
              time_limit: { type: :number, nullable: true, description: "Seconds" },
              memory_limit: { type: :integer, nullable: true, description: "MB" },
              score_type: { type: :string, enum: Dataset.score_types.keys },
              evaluation_type: { type: :string, enum: Dataset.evaluation_types.keys },
              score_param: { type: :string, nullable: true },
              main_filename: { type: :string, nullable: true },
              initializer_filename: { type: :string, nullable: true },
              network_access: { type: :boolean, description: "Programs may open TCP connections to the addresses on the judge host's allow list (see the sandbox network gate)" },
              testcase_count: { type: :integer },
              files: {
                type: :object, additionalProperties: false,
                properties: {
                  checker: { "$ref" => "#/components/schemas/Attachment" },
                  managers: { type: :array, items: { "$ref" => "#/components/schemas/Attachment" } },
                  data_files: { type: :array, items: { "$ref" => "#/components/schemas/Attachment" } },
                  initializers: { type: :array, items: { "$ref" => "#/components/schemas/Attachment" } }
                }
              }
            },
            required: %w[id problem_id name live score_type evaluation_type testcase_count files]
          },
          DatasetPayload: {
            type: :object,
            properties: {
              dataset: {
                type: :object,
                properties: {
                  name: { type: :string, description: "Defaults to the next free \"Dataset N\" on create" },
                  time_limit: { type: :number, description: "Seconds" },
                  memory_limit: { type: :integer, description: "MB" },
                  score_type: { type: :string, enum: Dataset.score_types.keys },
                  evaluation_type: { type: :string, enum: Dataset.evaluation_types.keys },
                  score_param: { type: :string },
                  main_filename: { type: :string },
                  initializer_filename: { type: :string },
                  network_access: { type: :boolean, description: "Admin only: silently ignored for other callers (never forced off)" }
                }
              }
            }
          },
          UserAdmin: {
            type: :object, additionalProperties: false,
            properties: {
              id: { type: :integer },
              login: { type: :string },
              full_name: { type: :string },
              alias: { type: :string, nullable: true },
              email: { type: :string, nullable: true },
              remark: { type: :string, nullable: true },
              enabled: { type: :boolean, nullable: true },
              activated: { type: :boolean, nullable: true },
              roles: { type: :array, items: { type: :string },
                       description: "Read-only: roles are granted via the web UI only" },
              group_ids: { type: :array, items: { type: :integer } }
            },
            required: %w[id login full_name roles group_ids]
          },
          UserPayload: {
            type: :object,
            properties: {
              user: {
                type: :object,
                properties: {
                  login: { type: :string, description: "3-30 chars, letters/digits/underscore" },
                  password: { type: :string, description: "4-50 chars. Blank on update keeps the current password." },
                  password_confirmation: { type: :string },
                  full_name: { type: :string },
                  email: { type: :string },
                  alias: { type: :string },
                  remark: { type: :string },
                  enabled: { type: :boolean, description: "Disabled users cannot log in or hold API tokens" },
                  group_ids: { type: :array, items: { type: :integer } }
                }
              }
            },
            required: %w[user]
          },
          TestcaseAdmin: {
            type: :object, additionalProperties: false,
            properties: {
              id: { type: :integer },
              dataset_id: { type: :integer },
              problem_id: { type: :integer },
              num: { type: :integer },
              group: { type: :integer, nullable: true },
              group_name: { type: :string, nullable: true },
              weight: { type: :integer, nullable: true },
              code_name: { type: :string, nullable: true }
            },
            required: %w[id dataset_id num]
          },
          TestcasePayload: {
            type: :object,
            properties: {
              testcase: {
                type: :object,
                properties: {
                  num: { type: :integer, description: "Defaults to the next free number on create. Display order is (group, num)." },
                  group: { type: :integer },
                  group_name: { type: :string },
                  weight: { type: :integer },
                  code_name: { type: :string }
                }
              },
              input: { type: :string, description: "Replacement input content (CRLF is normalized to LF)" },
              sol: { type: :string, description: "Replacement expected-output content" }
            }
          },
          ProblemPayload: {
            type: :object,
            properties: {
              problem: {
                type: :object,
                properties: {
                  name: { type: :string, description: "Short name (letters, numbers, ()[]-_ only); must be unique" },
                  full_name: { type: :string, description: "Display name (defaults to name on create)" },
                  available: { type: :boolean, description: "Visible/submittable for students (default false on create)" },
                  date_added: { type: :string, format: "date" },
                  test_allowed: { type: :boolean },
                  output_only: { type: :boolean },
                  difficulty: { type: :integer },
                  submission_filename: { type: :string },
                  compilation_type: { type: :string, enum: Problem.compilation_types.keys },
                  view_testcase: { type: :boolean },
                  view_submission: { type: :boolean },
                  markdown: { type: :boolean },
                  description: { type: :string },
                  url: { type: :string },
                  tag_ids: { type: :array, items: { type: :integer } },
                  group_ids: { type: :array, items: { type: :integer },
                               description: "Groups the problem belongs to. Editors keep edit access through their groups, so include one of yours." },
                  permitted_language_ids: { type: :array, items: { type: :integer },
                                            description: "Restrict submittable languages; empty array allows all" }
                }
              }
            },
            required: %w[problem]
          },
          ProblemAdmin: {
            type: :object, additionalProperties: false,
            description: "Management view of a problem (editor/admin endpoints)",
            properties: {
              id: { type: :integer },
              name: { type: :string },
              full_name: { type: :string },
              full_score: { type: :integer, nullable: true },
              available: { type: :boolean },
              test_allowed: { type: :boolean, nullable: true },
              output_only: { type: :boolean, nullable: true },
              view_testcase: { type: :boolean, nullable: true },
              view_submission: { type: :boolean, nullable: true },
              markdown: { type: :boolean, nullable: true },
              difficulty: { type: :integer, nullable: true },
              date_added: { type: :string, format: "date", nullable: true },
              url: { type: :string, nullable: true },
              description: { type: :string, nullable: true },
              submission_filename: { type: :string, nullable: true },
              compilation_type: { type: :string, enum: Problem.compilation_types.keys },
              live_dataset_id: { type: :integer, nullable: true },
              permitted_languages: {
                type: :array, nullable: true,
                items: {
                  type: :object, additionalProperties: false,
                  properties: { id: { type: :integer }, name: { type: :string }, ext: { type: :string } }
                },
                description: "Allowed languages, or null if all are allowed"
              },
              tag_ids: { type: :array, items: { type: :integer } },
              group_ids: { type: :array, items: { type: :integer } },
              has_statement: { type: :boolean },
              has_attachment: { type: :boolean }
            },
            required: %w[id name full_name available live_dataset_id]
          }
        }
      }
    }
  }

  config.openapi_specs["judge/v1.yaml"] = {
    openapi: "3.0.1",
    info: {
      title: "Cafe Grader Judge API",
      version: "v1",
      description: "API a remote judge worker uses to report itself and fetch files. Authenticated by a per-worker bearer token."
    },
    paths: {},
    servers: [
      { url: "{server}", variables: { server: { default: "https://your-server.example.com", description: "Server URL" } } }
    ],
    components: {
      securitySchemes: { bearer: { type: :http, scheme: :bearer } },
      parameters: {
        JudgeProtocol: { name: "X-Judge-Protocol", in: :header, required: true, schema: { type: :string, enum: %w[1] },
                         description: "Protocol version the worker speaks" },
        JudgeAgent: { name: "X-Judge-Agent", in: :header, required: false, schema: { type: :string },
                      description: "Version of the worker program" }
      },
      schemas: {
        Error: {
          type: :object, additionalProperties: false,
          properties: { error: { type: :string } }, required: %w[error]
        },
        TooLarge: {
          type: :object, additionalProperties: false,
          description: "A request body over limit_bytes (2 MB) is refused before it is read",
          properties: { error: { type: :string }, limit_bytes: { type: :integer } }, required: %w[error limit_bytes]
        },
        Invalid: {
          type: :object, additionalProperties: false,
          properties: { error: { type: :string }, details: { type: :array, items: { type: :string } } },
          required: %w[error details]
        },
        Ok: {
          type: :object, additionalProperties: false,
          properties: { ok: { type: :boolean } }, required: %w[ok]
        },
        ProgressRequest: {
          type: :object,
          properties: {
            lease: { type: :string, description: "The job's lease token from the claim" },
            events: {
              type: :array, minItems: 1, maxItems: 500,
              description: "Events, in any order; one with a (job, attempt, seq) already stored is skipped. An attempt stores at most (testcases x 3 + 100) events: a request that would pass that is refused (422)",
              items: {
                type: :object,
                properties: {
                  seq: { type: :integer, minimum: 1, description: "Unique per (job, attempt); a new attempt starts again at 1" },
                  type: { type: :string, enum: %w[claimed compiled run_started testcase note] },
                  at: { type: :string, format: "date-time" },
                  lane: { type: :string, description: "claimed" },
                  runner: { type: :string, description: "claimed" },
                  ok: { type: :boolean, description: "compiled" },
                  compiler_message: { type: :string, description: "compiled; kept to 15,000 characters" },
                  elapsed_ms: { type: :integer, description: "compiled" },
                  runners: { type: :integer, description: "run_started" },
                  testcase_id: { type: :integer, minimum: 1, description: "testcase; must be in the job's snapshot" },
                  result: { type: :string, enum: %w[correct wrong partial time_limit memory_limit crash unknown_error grader_error], description: "testcase" },
                  time_ms: { type: :integer, description: "testcase" },
                  memory_kb: { type: :integer, description: "testcase" },
                  score: { type: :number, description: "testcase" },
                  result_text: { type: :string, description: "testcase; cut to 250" },
                  isolate_message: { type: :string, description: "testcase; cut to 255" },
                  cpu_ms: { type: :integer, description: "testcase, timeline only" },
                  wall_ms: { type: :integer, description: "testcase, timeline only" },
                  text: { type: :string, description: "note; cut to 1 KB" }
                },
                required: %w[seq type]
              }
            }
          },
          required: %w[lease events]
        },
        FailureReport: {
          type: :object,
          description: "What an agent reports when a job could not be graded (spec 6.6). The class decides what the server does: a job fault is spent on the job and excludes the worker; a worker or capability fault returns the job unspent; a dataset fault quarantines the dataset (a first file_gone renews the snapshot instead); fetch_failed returns the job unspent.",
          properties: {
            class: { type: :string, enum: CafeJudge::Failure::CLASSES },
            phase: { type: :string, enum: CafeJudge::Failure::PHASES },
            testcase_id: { type: :integer },
            message: { type: :string, description: "For staff; cut to 2,000 characters" },
            message_for_user: { type: :string, description: "What the student sees if the job ends as a grading error; cut to 250" },
            exception: { type: :string, description: "Cut to 1,000 characters" },
            isolate_meta: { type: :object, properties: { status: { type: :string }, message: { type: :string } } },
            agent_log_tail: { type: :string, description: "The last 8 KB of the job's log" },
            job_dir: { type: :string }
          },
          required: %w[class phase]
        },
        CompleteRequest: {
          type: :object,
          properties: {
            lease: { type: :string, description: "The job's lease token from the claim" },
            outcome: { type: :string, enum: %w[done compilation_error infrastructure_error],
                       description: "done: every testcase has a result (the server scores from the job's snapshot; the worker never sends points). compilation_error: after a compiled event with ok false. infrastructure_error: with a failure report." },
            max_runtime_ms: { type: :integer, description: "Kept on the timeline only" },
            peak_memory_kb: { type: :integer, description: "Kept on the timeline only" },
            failure: { "$ref" => "#/components/schemas/FailureReport" }
          },
          required: %w[lease outcome]
        },
        CompleteOk: {
          type: :object, additionalProperties: false,
          properties: {
            ok: { type: :boolean },
            regraded: { type: :boolean, description: "done only: the dataset's testcases changed during grading, so a new generation was started (T7)" },
            transition: { type: :string, enum: %w[T9 T10 T10a T11 T11_resnapshot server], description: "infrastructure_error only: the transition the failure report caused" }
          },
          required: %w[ok]
        },
        ResultsMissing: {
          type: :object, additionalProperties: false,
          properties: {
            error: { type: :string, enum: ["results missing"] },
            missing: { type: :array, maxItems: 100, items: { type: :integer }, description: "Snapshot testcase ids with no result (at most 100); nothing was changed" }
          },
          required: %w[error missing]
        },
        ReleaseRequest: {
          type: :object,
          properties: { lease: { type: :string, description: "The job's lease token from the claim" } },
          required: %w[lease]
        },
        UnsupportedProtocol: {
          type: :object, additionalProperties: false,
          properties: {
            error: { type: :string },
            supported: { type: :object, properties: { min: { type: :integer }, max: { type: :integer } }, required: %w[min max] }
          },
          required: %w[error supported]
        },
        ClaimReply: {
          type: :object, additionalProperties: false,
          properties: {
            jobs: { type: :array, items: { type: :object, description: "A job envelope as in lib/cafe_judge/envelope_schema.json (files form, with lease): job.id, job.attempt, job.lease and server are filled in" } },
            retry_after_ms: { type: :integer, description: "0 when jobs are returned, else the poll interval" }
          },
          required: %w[jobs retry_after_ms]
        },
        Policy: {
          type: :object, additionalProperties: false,
          properties: {
            paused: { type: :boolean },
            pause_reason: { type: :string, nullable: true },
            max_concurrency: { type: :integer, nullable: true },
            max_runners_per_job: { type: :integer, nullable: true },
            allowed_kinds: { type: :array, items: { type: :string } },
            lease_seconds: { type: :integer },
            poll_ms: { type: :integer },
            lost: { type: :array, items: { type: :integer }, description: "Jobs whose lease the worker no longer holds" }
          },
          required: %w[paused pause_reason max_concurrency max_runners_per_job allowed_kinds lease_seconds poll_ms lost]
        }
      }
    }
  }

  config.openapi_format = :yaml
end
