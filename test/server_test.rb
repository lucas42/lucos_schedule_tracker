require_relative "test_helper"
require "minitest/autorun"
require "net/http"
require "json"
require "socket"
require "sqlite3"
require "tempfile"
require "timeout"

class ServerRoutingTest < Minitest::Test
	SERVER_RB = File.expand_path("../server.rb", __dir__).freeze

	def setup
		# Unique SQLite file per test — no shared state between tests.
		@db_file = Tempfile.new(["schedule_tracker_test", ".sqlite"])
		@db_file.close

		# Capture server logs so failures are diagnosable.
		@server_log = Tempfile.new(["schedule_tracker_server", ".log"])
		@server_log.close

		# Grab a free port from the OS.
		port_socket = TCPServer.new("127.0.0.1", 0)
		@test_port = port_socket.addr[1].to_s
		port_socket.close

		# Spawn a fresh server for this test.
		@server_pid = spawn(
			{ "PORT" => @test_port, "DB_PATH" => @db_file.path },
			"ruby", SERVER_RB,
			out: @server_log.path,
			err: [@server_log.path, "a"]
		)

		# Wait up to 2 s for the server to accept connections.
		20.times do
			TCPSocket.new("127.0.0.1", @test_port.to_i).close
			break
		rescue Errno::ECONNREFUSED
			sleep 0.1
		end
	end

	def teardown
		Process.kill("TERM", @server_pid) rescue nil
		Process.wait(@server_pid) rescue nil
		unless failures.empty?
			puts "\n--- Server log for #{name} ---"
			begin
				puts File.read(@server_log.path)
			rescue StandardError => e
				puts "(log unavailable: #{e.message})"
			end
			puts "--- End server log ---"
		end
		@server_log.unlink rescue nil
		@db_file.unlink rescue nil
	end

	def get_request(path)
		Net::HTTP.start("127.0.0.1", @test_port.to_i) { |h| h.get(path) }
	end

	def post_json(path, body)
		Net::HTTP.start("127.0.0.1", @test_port.to_i) do |h|
			req = Net::HTTP::Post.new(path, "Content-Type" => "application/json")
			req.body = JSON.dump(body)
			h.request(req)
		end
	end

	def delete_request(path)
		Net::HTTP.start("127.0.0.1", @test_port.to_i) { |h| h.delete(path) }
	end

	# Regression: the doubled path must now return 404, not 202.
	def test_doubled_report_status_path_returns_404
		response = post_json("/report-status/report-status", { "system" => "test", "frequency" => 60, "status" => "success" })
		assert_equal "404", response.code
	end

	# v1 /report-status is retired and must return 410 Gone.
	def test_report_status_returns_410_gone
		response = post_json("/report-status", { "system" => "test", "frequency" => 60, "status" => "success" })
		assert_equal "410", response.code
	end

	# The 410 response body is JSON pointing callers at v2.
	def test_report_status_410_body_points_to_v2
		response = post_json("/report-status", { "system" => "test", "frequency" => 60, "status" => "success" })
		body = JSON.parse(response.body)
		assert_equal "/v2/report-status", body["see"]
	end

	# Any completely unknown path must return 404.
	def test_unknown_path_returns_404
		response = get_request("/does-not-exist")
		assert_equal "404", response.code
	end

	# /_info with extra path segments must return 404.
	def test_info_with_extra_path_returns_404
		response = get_request("/_info/extra")
		assert_equal "404", response.code
	end

	# /_info itself must still return 200.
	def test_info_returns_200
		response = get_request("/_info")
		assert_equal "200", response.code
	end

	def job_list_check
		response = get_request("/_info")
		assert_equal "200", response.code
		check = JSON.parse(response.body)["checks"]["job-list"]
		refute_empty check["techDetail"]
		check
	end

	def report(status)
		body = { "system" => "lucos_test", "job_name" => "job", "frequency" => 60, "status" => status }
		post_json("/v2/report-status", body)
	end

	def test_job_list_check_passes_when_there_is_a_job
		report("success")
		assert job_list_check["ok"]
	end

	def test_job_list_check_ignores_failing_jobs
		5.times { report("error") }
		refute JSON.parse(get_request("/jobs").body).first["check"]["ok"]
		assert job_list_check["ok"]
	end

	def test_job_list_check_fails_when_the_list_is_empty
		check = job_list_check
		refute check["ok"]
		assert_equal "The job list is empty", check["debug"]
	end

	def test_job_list_check_fails_when_the_list_cannot_be_read
		report("success")
		raw_db = SQLite3::Database.new(@db_file.path)
		raw_db.execute("DROP TABLE schedule_v3")
		raw_db.close

		check = job_list_check
		refute check["ok"]
		assert_match(/no such table/, check["debug"])
	end
end

class V2ServerRoutingTest < ServerRoutingTest
	# ── v2 POST /v2/report-status ────────────────────────────────────────────

	def test_v2_report_status_happy_path_returns_202
		body = { "system" => "lucos_arachne", "job_name" => "ingestor_dbpedia", "frequency" => 86_400, "status" => "success" }
		response = post_json("/v2/report-status", body)
		assert_equal "202", response.code
	end

	def test_v2_report_status_omitted_job_name_returns_400
		body = { "system" => "lucos_arachne", "frequency" => 86_400, "status" => "success" }
		response = post_json("/v2/report-status", body)
		assert_equal "400", response.code
	end

	def test_v2_report_status_empty_job_name_returns_400
		body = { "system" => "lucos_arachne", "job_name" => "", "frequency" => 86_400, "status" => "success" }
		response = post_json("/v2/report-status", body)
		assert_equal "400", response.code
	end

	def test_v2_report_status_null_job_name_returns_400
		body = { "system" => "lucos_arachne", "job_name" => nil, "frequency" => 86_400, "status" => "success" }
		response = post_json("/v2/report-status", body)
		assert_equal "400", response.code
	end

	def test_v2_report_status_non_string_job_name_returns_400
		body = { "system" => "lucos_arachne", "job_name" => 42, "frequency" => 86_400, "status" => "success" }
		response = post_json("/v2/report-status", body)
		assert_equal "400", response.code
	end

	def test_v2_report_status_missing_system_returns_400
		response = post_json("/v2/report-status", { "frequency" => 60, "status" => "success" })
		assert_equal "400", response.code
	end

	def test_v2_report_status_missing_frequency_returns_400
		response = post_json("/v2/report-status", { "system" => "test", "status" => "success" })
		assert_equal "400", response.code
	end

	def test_v2_report_status_missing_status_returns_400
		response = post_json("/v2/report-status", { "system" => "test", "frequency" => 60 })
		assert_equal "400", response.code
	end

	def test_v2_report_status_with_extra_path_segment_returns_404
		response = post_json("/v2/report-status/extra", { "system" => "test", "frequency" => 60, "status" => "success" })
		assert_equal "404", response.code
	end

	# ── v1 POST is retired — 410 must apply even after v2 is active ──────────

	def test_v1_report_status_returns_410_after_v2_added
		response = post_json("/report-status", { "system" => "test", "frequency" => 60, "status" => "success" })
		assert_equal "410", response.code
	end

	# ── v2 DELETE /v2/schedule/{system}/{job_name} ────────────────────────────

	def test_v2_delete_existing_row_returns_204
		body = { "system" => "lucos_arachne", "job_name" => "my_job", "frequency" => 3_600, "status" => "success" }
		post_json("/v2/report-status", body)
		response = delete_request("/v2/schedule/lucos_arachne/my_job")
		assert_equal "204", response.code
	end

	def test_v2_delete_nonexistent_row_returns_204
		response = delete_request("/v2/schedule/nonexistent_system/nonexistent_job")
		assert_equal "204", response.code
	end

	def test_v2_delete_missing_job_name_returns_404
		response = delete_request("/v2/schedule/lucos_arachne")
		assert_equal "404", response.code
	end

	def test_v2_delete_extra_path_segment_returns_404
		response = delete_request("/v2/schedule/lucos_arachne/my_job/extra")
		assert_equal "404", response.code
	end

	# ── v1 DELETE removes (system, '') rows — needed for the post-migration cleanup pass ──

	def test_v1_delete_addresses_empty_job_name_row
		# Seed a v1-shaped row directly in the database (v1 POST is now 410 Gone).
		raw_db = SQLite3::Database.new(@db_file.path)
		tbl = "schedule_v3"
		raw_db.execute(
			"INSERT INTO #{tbl}(system, job_name, frequency, last_success, error_count) VALUES(?, ?, ?, datetime('now'), 0)",
			["cleanup_sys", "", 3_600]
		)
		raw_db.close

		jobs_before = JSON.parse(get_request("/jobs").body)
		assert jobs_before.any? { |j| j["system"] == "cleanup_sys" }, "Row should appear in /jobs before delete"

		response = delete_request("/schedule/cleanup_sys")
		assert_equal "204", response.code

		jobs_after = JSON.parse(get_request("/jobs").body)
		refute jobs_after.any? { |j| j["system"] == "cleanup_sys" }, "Row should be gone from /jobs after v1 delete"
	end

	# ── v1 POST returns 410; no row is written ────────────────────────────────

	def test_v1_post_does_not_write_any_row
		post_json("/report-status", { "system" => "shared_sys", "frequency" => 3_600, "status" => "success" })

		jobs = JSON.parse(get_request("/jobs").body)
		assert_equal 0, jobs.select { |j| j["system"] == "shared_sys" }.length,
			"v1 POST (now 410 Gone) must not write any row"
	end

	# ── GET /jobs ─────────────────────────────────────────────────────────────

	def test_jobs_returns_empty_array_when_no_rows
		response = get_request("/jobs")
		assert_equal "200", response.code
		assert_equal [], JSON.parse(response.body)
	end

	def test_jobs_returns_populated_entries
		body = { "system" => "lucos_arachne", "job_name" => "my_job", "frequency" => 3_600, "status" => "success" }
		post_json("/v2/report-status", body)
		jobs = JSON.parse(get_request("/jobs").body)
		assert_equal 1, jobs.length
		job = jobs.first
		assert_equal "lucos_arachne", job["system"]
		assert_equal "my_job", job["job_name"]
		assert job["check"]["ok"]
		assert job["metrics"]["age"].key?("value")
		assert job["metrics"]["errors"].key?("value")
	end

	def test_jobs_with_extra_path_segment_returns_404
		response = get_request("/jobs/extra")
		assert_equal "404", response.code
	end

	# Sends raw bytes, then returns the server's full response (or nil if the
	# server closed the connection without replying).
	def raw_request(payload, wait: 5)
		sock = TCPSocket.new("127.0.0.1", @test_port.to_i)
		sock.write(payload)
		response = begin
			Timeout.timeout(wait) { sock.read }
		rescue Errno::ECONNRESET
			# Server closed with unread request bytes still pending, so the OS reset the connection.
			""
		end
		sock.close
		response.empty? ? nil : response
	end

	def test_idle_connection_is_closed_with_408
		started = Time.now
		response = raw_request("", wait: 20)
		assert_match(%r{\AHTTP/1\.1 408}, response)
		assert_operator Time.now - started, :<, 15
	end

	def test_post_without_content_length_returns_411
		response = raw_request("POST /v2/report-status HTTP/1.1\r\nContent-Type: application/json\r\n\r\n")
		assert_match(%r{\AHTTP/1\.1 411}, response)
	end

	def test_post_with_oversized_content_length_returns_413_without_reading_body
		head = "POST /v2/report-status HTTP/1.1\r\nContent-Type: application/json\r\n"
		response = raw_request("#{head}Content-Length: 1000000\r\n\r\n")
		assert_match(%r{\AHTTP/1\.1 413}, response)
	end

	def test_post_with_negative_content_length_returns_400
		head = "POST /v2/report-status HTTP/1.1\r\nContent-Type: application/json\r\n"
		response = raw_request("#{head}Content-Length: -5\r\n\r\n")
		assert_match(%r{\AHTTP/1\.1 400}, response)
	end

	def test_overlong_header_line_is_rejected
		response = raw_request("GET /_info HTTP/1.1\r\nX-Junk: #{"a" * 20_000}\r\n\r\n")
		assert_nil(response) unless response&.start_with?("HTTP/1.1 431")
		refute_match(/200 OK/, response.to_s)
		50.times do
			break if File.read(@server_log.path).include?(" 431 ")

			sleep 0.1
		end
		assert_includes File.read(@server_log.path), " 431 "
	end

	def test_too_many_header_lines_returns_431
		headers = (1..150).map { |n| "X-H#{n}: v\r\n" }.join
		response = raw_request("GET /_info HTTP/1.1\r\n#{headers}\r\n")
		assert_match(%r{\AHTTP/1\.1 431}, response)
	end
end
