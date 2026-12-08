##############################################################################
##
##  Decor application machinery core
##  2014-2026 (c) Vladi Belperchinov-Shabanski "Cade"
##  <cade@noxrun.com> <cade@bis.bg> <cade@cpan.org>
##
##  LICENSE: GPLv2
##
##############################################################################
##
##  hidden "_" input which keeps the page session for a plain <form>, used
##  as <&session_keeper> in the templates. Web::Reactor used to set it in
##  every render as FORM_INPUT_SESSION_KEEPER, now only HTML::Form writes
##  its own "_" field, so plain forms get it from here
##
##############################################################################
package decor::actions::session_keeper;
use strict;
use Web::Reactor::HTML;

sub main
{
  my $reo = shift;

  my $ah = $reo->args_here();

  return html_element( 'input', undef, type => 'hidden', name => '_', value => $ah );
}

1;
