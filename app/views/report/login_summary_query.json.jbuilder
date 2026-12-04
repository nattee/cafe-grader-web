json.draw params['draw']&.to_i
json.recordsTotal @recordsTotal
json.recordsFiltered @recordsFiltered
json.data do
  json.array! @users do |user|
    # login_text, ip_address and cookie are HTML: their columns skip the
    # table's default escaping, so every value is escaped here.
    json.login_text "<a href='#{stat_user_admin_path(user[:id])}'>(#{h user[:login]})</a> #{h user[:full_name]}"
    json.count user[:count]
    json.earliest user[:min].strftime('%Y-%m-%d %H:%M')
    json.latest user[:max].strftime('%Y-%m-%d %H:%M')
    json.ip_address user[:ip].map { |ip| h ip }.join('<br/>')
    json.cookie user[:cookie].map { |c| h c }.join('<br/>')
  end
end
