FROM ruby:4.0.10-alpine
ARG VERSION
ENV VERSION=$VERSION

WORKDIR /usr/src/app

COPY src/Gemfile src/Gemfile.lock ./
RUN bundle config set --local frozen true && bundle config set --local without "test lint" && bundle install

COPY src/*.rb .

CMD ["ruby", "server.rb"]
