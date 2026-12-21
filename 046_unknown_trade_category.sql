-- 046: «مش عارفة — فني يبص» — a customer who does not know the trade.
-- Any technician with a trade in that governorate sees it; the fee shown is only a guide.
create or replace function public._specialty_matches(p_specialty text, p_category text)
returns boolean language sql immutable as $$
    select p_specialty is null
        or p_category is null
        or p_category = 'مش عارفة — فني يبص'
        or p_specialty = p_category
        or (p_specialty = 'تكييف' and p_category = 'تبريد وتكييف')
        or (p_specialty = 'تبريد وتكييف' and p_category = 'تكييف');
$$;
