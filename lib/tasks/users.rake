namespace :users do
  # For operators with shell access, typically on a fresh install before
  # outgoing mail is set up:
  #
  #   bin/rails "users:verify_email[you@example.com]"
  desc "Mark a user's email address as verified"
  task :verify_email, [:email] => :environment do |_task, args|
    email = args[:email].to_s.strip.downcase
    abort "Usage: bin/rails \"users:verify_email[you@example.com]\"" if email.blank?

    user = User.find_by(email: email)
    abort "No user with the email #{email}" unless user

    if user.email_verified?
      puts "#{user.email} was already verified at #{user.email_verified_at}."
    else
      user.verify_email!
      puts "Verified #{user.email}."
    end
  end
end
