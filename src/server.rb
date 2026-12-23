#!/usr/bin/ruby

require 'net/http'
require 'uri'
require 'json'
require 'time'
require 'timeout'
require './database.rb'

REQUEST_TIMEOUT_SECONDS = 10
MAX_HEADER_LINE_BYTES = 8192
MAX_HEADER_LINES = 100
MAX_BODY_BYTES = 64 * 1024

class RequestRejected < StandardError
	attr_reader :status, :reason
	def initialize(status, reason)
		@status = status
		@reason = reason
		super(reason)
	end
end

$stdout.sync = true
$stderr.sync = true
Thread.abort_on_exception = true

db_path = ENV['DB_PATH'] || "/var/lib/schedule_tracker/schedule.sqlite"
db = Database.new(db_path)

port = ENV['PORT'] || raise("Enviornment Variable PORT not set")
server = TCPServer.open(port)
puts 'server running on port '+port
loop {
	Thread.start(server.accept) do |client|
		request_time = Time.now.utc.iso8601
		status = "?"
		header = nil
		uristr = "/"
		remote_ip = "unknown_client"
		user_agent = "-"
		begin
			_, _, _, remote_ip = client.peeraddr
			deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + REQUEST_TIMEOUT_SECONDS
			remaining = -> { [deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0.001].max }
			header_line_count = 0
			request_length = nil
			request_type = nil
			Timeout.timeout(remaining.call) do
				while line = client.gets(MAX_HEADER_LINE_BYTES)
					header_line_count += 1
					if !line.end_with?("\n") || header_line_count > MAX_HEADER_LINES
						header ||= "-"
						raise RequestRejected.new(431, "Request Header Fields Too Large")
					end
					if header.nil?
						header = line.strip
					end
					if line.start_with?("Content-Length: ")
						request_length = line.split(': ')[1].strip.to_i
					end
					if line.start_with?("Content-Type: ")
						request_type = line.split(': ')[1].strip
					end
					if line.start_with?("User-Agent: ")
						user_agent = line.split(': ', 2)[1].strip
					end
					if line == "\r\n"
						break
					end
				end
			end
			if header.nil?
				puts "Incomplete HTTP request, closing connection to "+remote_ip
				client.close
				next
			end
			header_parts = header.split(' ')
			http_method = header_parts[0].upcase
			uristr = header_parts[1]
			uri = URI(uristr)
			path = uri.path.gsub('..','').split('/')
			body = nil
			if http_method == "POST"
				raise RequestRejected.new(411, "Length Required") if request_length.nil?
				raise RequestRejected.new(400, "Bad Request") if request_length < 0
				raise RequestRejected.new(413, "Payload Too Large") if request_length > MAX_BODY_BYTES
				raw_body = Timeout.timeout(remaining.call) { client.read(request_length) }
				if request_type == "application/json"
					begin
						body = JSON.parse(raw_body)
					rescue Exception => e
						raise "Can't parse JSON: "+e.message
					end
				else
					raise "This endpoint doesn't support "+(request_type||"unknown file type")
				end
			end
			case path[1]
				when 'report-status'
					raise "File Not Found" if path.length > 2
					$stderr.puts "WARN: v1 /report-status called (User-Agent: #{user_agent}) — this endpoint has been retired"
					status = 410
					gone_body = {
						error: "Gone",
						message: "The v1 /report-status endpoint has been retired. Use /v2/report-status instead.",
						see: "/v2/report-status",
						adr: "https://github.com/lucas42/lucos/blob/main/docs/adr/0004-scheduled-jobs-monitoring-architecture.md",
					}.to_json
					client.puts("HTTP/1.1 410 Gone")
					client.puts("Content-Type: application/json")
					client.puts("")
					client.puts(gone_body)
				when 'schedule'
					system_name = path[2] && URI.decode_www_form_component(path[2])
					if system_name.nil? || system_name.empty?
						raise "File Not Found"
					end
					if http_method == "DELETE"
						db.deleteSchedule(system_name)
						status = 204
						client.puts("HTTP/1.1 204 No Content")
						client.puts("")
					else
						status = 405
						client.puts("HTTP/1.1 405 Method Not Allowed")
						client.puts("Allow: DELETE")
						client.puts("Content-Type: text/plain")
						client.puts("")
						client.puts("Endpoint only accepts DELETE requests")
					end
				when 'v2'
					case path[2]
					when 'report-status'
						raise "File Not Found" if path.length > 3
						if http_method == "POST"
							['system', 'frequency', 'status'].each { |field|
								if body[field].nil?
									raise "Bad Request: Missing `#{field}` field"
								end
							}
							frequency = body['frequency'].to_i
							if frequency == 0
								raise "Bad Request: `frequency` must be a positive integer"
							end
							job_name = body['job_name']
							unless job_name.is_a?(String) && !job_name.empty?
								raise "Bad Request: `job_name` is required and must be a non-empty string"
							end
							case body['status']
							when "success"
								db.updateScheduleSuccess(body['system'], frequency, job_name)
							when "error"
								db.updateScheduleError(body['system'], frequency, body['message'], job_name)
							else
								raise "Bad Request: Unrecognised value for `status` '#{body['status']}'"
							end
							status = 202
							client.puts("HTTP/1.1 202 Accepted")
							client.puts("")
						else
							status = 405
							client.puts("HTTP/1.1 405 Method Not Allowed")
							client.puts("Allow: POST")
							client.puts("Content-Type: text/plain")
							client.puts("")
							client.puts("Endpoint only accepts POST requests")
						end
					when 'schedule'
						raise "File Not Found" if path.length > 5
						system_name = path[3] && URI.decode_www_form_component(path[3])
						job_name = path[4] && URI.decode_www_form_component(path[4])
						if system_name.nil? || system_name.empty? || job_name.nil? || job_name.empty?
							raise "File Not Found"
						end
						if http_method == "DELETE"
							db.deleteScheduleV2(system_name, job_name)
							status = 204
							client.puts("HTTP/1.1 204 No Content")
							client.puts("")
						else
							status = 405
							client.puts("HTTP/1.1 405 Method Not Allowed")
							client.puts("Allow: DELETE")
							client.puts("Content-Type: text/plain")
							client.puts("")
							client.puts("Endpoint only accepts DELETE requests")
						end
					else
						raise "File Not Found"
					end
				when 'jobs'
					raise "File Not Found" if path.length > 2
					if http_method == "GET"
						status = 200
						client.puts("HTTP/1.1 200 OK")
						client.puts("Content-Type: application/json; Charset=UTF-8")
						client.puts("")
						client.puts(db.getJobs.to_json)
					else
						status = 405
						client.puts("HTTP/1.1 405 Method Not Allowed")
						client.puts("Allow: GET")
						client.puts("Content-Type: text/plain")
						client.puts("")
						client.puts("Endpoint only accepts GET requests")
					end
				when "_info"
					raise "File Not Found" if path.length > 2
					status = 200
					info = {
						:system => "lucos_schedule_tracker",
						:checks => { "job-list" => db.getJobListCheck },
						:metrics => {},
						:ci => {
							:circle => "gh/lucas42/lucos_schedule_tracker",
						},
						:network_only => true,
						:show_on_homepage => false,
					}
					client.puts("HTTP/1.1 200 OK")
					client.puts("Content-Type: application/json; Charset=UTF-8")
					client.puts("")
					client.puts(info.to_json)
				else
					raise "File Not Found"
				end
		rescue RequestRejected, Timeout::Error => e
			if e.is_a?(Timeout::Error)
				status = 408
				reason = "Request Timeout"
			else
				status = e.status
				reason = e.reason
			end
			begin
				client.puts("HTTP/1.1 #{status} #{reason}")
				client.puts("Content-Type: text/plain")
				client.puts("Connection: close")
				client.puts
				client.puts(reason)
			rescue Exception => rescueException
				puts "Failed to send #{status} to client: "+rescueException.message
			end
			puts remote_ip+" - - \""+(header || "-")+"\" ["+request_time+"] "+status.to_s+" - \""+user_agent+"\""
			client.close
			next
		rescue Exception => e
			if header.nil?
				puts "Exception occurred before HTTP request was completed "+remote_ip
				puts e.message
				puts e.backtrace
				client.close
				next
			end
			begin
				if e.message.end_with?("Not Found")
					status = 404
					client.puts("HTTP/1.1 404 "+e.message)
					client.puts("Content-Type: text/plain")
					client.puts
					client.puts(e.message)
				elsif e.message.start_with?("Bad Request") || e.message.start_with?("Can't parse JSON")
					status = 400
					client.puts("HTTP/1.1 400 Bad Request")
					client.puts("Content-Type: text/plain")
					client.puts
					client.puts(e.message)
				elsif e.message.start_with?("This endpoint doesn't support")
					status = 415
					client.puts("HTTP/1.1 415 Unsupported Media Type")
					client.puts("Content-Type: text/plain")
					client.puts
					client.puts(e.message)
				else
					status = 500
					client.puts("HTTP/1.1 500 Internal Error")
					client.puts("Content-Type: text/plain")
					client.puts
					client.puts(e.message)
					client.puts(e.backtrace)
					puts e.message
					puts e.backtrace
				end
			rescue Exception => rescueException
				puts "Failed to send error page to client"
				puts e.message
				puts e.backtrace
				puts rescueException.message
				puts rescueException.backtrace
			end
		end
		puts remote_ip+" - - \""+header+"\" ["+request_time+"] "+status.to_s+" - \""+user_agent+"\""
		client.close
	end
}
