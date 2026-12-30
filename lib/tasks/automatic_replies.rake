namespace :deliveries do
  desc "Count automatic replies that were kept as bounces as delivered (used on boot, see AutomaticRepliesBackfill)"
  task correct_automatic_replies: :environment do
    done = AutomaticRepliesBackfill.run
    puts "[automatic replies] #{done[:deliveries]} deliveries corrected, #{done[:suppressions]} suppressions lifted" if done
  end
end
