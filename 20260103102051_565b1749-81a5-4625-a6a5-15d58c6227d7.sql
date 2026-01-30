-- Add referral_code to profiles
ALTER TABLE public.profiles 
ADD COLUMN IF NOT EXISTS referral_code text UNIQUE,
ADD COLUMN IF NOT EXISTS referred_by uuid REFERENCES public.profiles(id);

-- Generate referral codes for existing profiles
UPDATE public.profiles 
SET referral_code = LOWER(SUBSTRING(MD5(RANDOM()::text) FROM 1 FOR 8))
WHERE referral_code IS NULL;

-- Create referrals tracking table
CREATE TABLE public.referrals (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  referrer_id uuid NOT NULL REFERENCES public.profiles(id),
  referred_id uuid NOT NULL REFERENCES public.profiles(id),
  signup_bonus_paid boolean NOT NULL DEFAULT false,
  total_commission_earned numeric NOT NULL DEFAULT 0,
  created_at timestamp with time zone NOT NULL DEFAULT now(),
  UNIQUE(referred_id)
);

-- Enable RLS
ALTER TABLE public.referrals ENABLE ROW LEVEL SECURITY;

-- Users can view their own referrals (as referrer)
CREATE POLICY "Users can view their referrals"
ON public.referrals
FOR SELECT
USING (referrer_id IN (SELECT id FROM public.profiles WHERE user_id = auth.uid()));

-- Admins can manage all referrals
CREATE POLICY "Admins can manage referrals"
ON public.referrals
FOR ALL
USING (has_role(auth.uid(), 'admin'::app_role));

-- Function to generate unique referral code
CREATE OR REPLACE FUNCTION public.generate_referral_code()
RETURNS text
LANGUAGE plpgsql
AS $$
DECLARE
  new_code text;
  code_exists boolean;
BEGIN
  LOOP
    new_code := LOWER(SUBSTRING(MD5(RANDOM()::text) FROM 1 FOR 8));
    SELECT EXISTS(SELECT 1 FROM public.profiles WHERE referral_code = new_code) INTO code_exists;
    EXIT WHEN NOT code_exists;
  END LOOP;
  RETURN new_code;
END;
$$;

-- Function to process referral on new signup
CREATE OR REPLACE FUNCTION public.process_referral_signup(
  p_new_user_id uuid,
  p_referral_code text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_referrer_profile_id uuid;
  v_new_user_profile_id uuid;
BEGIN
  -- Get referrer profile id
  SELECT id INTO v_referrer_profile_id
  FROM public.profiles
  WHERE referral_code = p_referral_code;

  IF v_referrer_profile_id IS NULL THEN
    RETURN; -- Invalid referral code
  END IF;

  -- Get new user's profile id
  SELECT id INTO v_new_user_profile_id
  FROM public.profiles
  WHERE user_id = p_new_user_id;

  IF v_new_user_profile_id IS NULL THEN
    RETURN; -- Profile not found
  END IF;

  -- Prevent self-referral
  IF v_referrer_profile_id = v_new_user_profile_id THEN
    RETURN;
  END IF;

  -- Check if already referred
  IF EXISTS(SELECT 1 FROM public.referrals WHERE referred_id = v_new_user_profile_id) THEN
    RETURN;
  END IF;

  -- Update new user's referred_by
  UPDATE public.profiles
  SET referred_by = v_referrer_profile_id
  WHERE id = v_new_user_profile_id;

  -- Create referral record
  INSERT INTO public.referrals (referrer_id, referred_id, signup_bonus_paid)
  VALUES (v_referrer_profile_id, v_new_user_profile_id, true);

  -- Give referrer $0.10 signup bonus
  UPDATE public.profiles
  SET balance = balance + 0.10,
      total_earned = total_earned + 0.10
  WHERE id = v_referrer_profile_id;
END;
$$;

-- Function to give referrer 10% commission on task approval
CREATE OR REPLACE FUNCTION public.process_referral_commission()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_profile_id uuid;
  v_referrer_profile_id uuid;
  v_commission numeric;
BEGIN
  -- Only process when status changes to approved
  IF NEW.status = 'approved' AND (OLD.status IS NULL OR OLD.status != 'approved') THEN
    -- Get user's profile
    SELECT id, referred_by INTO v_user_profile_id, v_referrer_profile_id
    FROM public.profiles
    WHERE user_id = NEW.user_id;

    -- If user was referred, give referrer 10% commission
    IF v_referrer_profile_id IS NOT NULL AND NEW.reward_amount IS NOT NULL THEN
      v_commission := NEW.reward_amount * 0.10;

      -- Add commission to referrer's balance
      UPDATE public.profiles
      SET balance = balance + v_commission,
          total_earned = total_earned + v_commission
      WHERE id = v_referrer_profile_id;

      -- Update referral record
      UPDATE public.referrals
      SET total_commission_earned = total_commission_earned + v_commission
      WHERE referrer_id = v_referrer_profile_id AND referred_id = v_user_profile_id;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

-- Create trigger for referral commission
DROP TRIGGER IF EXISTS on_task_approval_referral_commission ON public.task_submissions;
CREATE TRIGGER on_task_approval_referral_commission
  AFTER UPDATE ON public.task_submissions
  FOR EACH ROW
  EXECUTE FUNCTION public.process_referral_commission();